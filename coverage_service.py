"""Read-only log analysis; writes only the app-created coverage report in Drive.

No vehicle access, credentials, tuning commands, or automatic tune approval.
Run with --watch --config drive-sync.json on the Windows analysis laptop.
"""
import argparse
from collections import defaultdict
from datetime import datetime, timezone
import hashlib
import json
import math
from statistics import median
import os
from pathlib import Path
import shutil
import tempfile
import time

from import_recording import read_journal
import drive_coverage

CAMPAIGN = 'unitronic-baseline-v1'
REPORT_NAME = 'Wattune-coverage-v1.json'
TARGETS = {
    'warm_idle': ('Fully warm idle', 5, 'Stationary with the engine running and both oil and coolant at 80°C or more. Normal stops count.'),
    'warm_cruise': ('Fully warm steady driving', 20, 'Moving at 20+ km/h with speed varying by no more than 5 km/h across a full 10-second window.'),
    'stop_go': ('Stop-and-go operation', 15, 'Complete 60-second windows with repeated transitions between stationary and moving. No stale speed samples.'),
    'warm_operation': ('Fully warm operation', 30, 'Oil and coolant at least 80°C. A baseline collection estimate only.'),
}

def diagnostic_context(events, channels):
    # Summarize actual trim observations once each. Never assign a counter
    # change to an exact firing, shift or instant between two ECU test results.
    state = {}
    trims = defaultdict(list)
    for e in events:
        key = e['channel']
        state[key] = e
        if key not in ('long_trim', 'short_trim'): continue
        def recent(name, age):
            prev = state.get(name)
            if prev and e['elapsed_mono_s']-prev['elapsed_mono_s'] <= age:
                return prev['value']
        rpm, speed, pedal = recent('rpm', .3), recent('speed', .3), recent('vw_pedal', .3)
        if None in (rpm, speed, pedal) or rpm < 500: continue
        if (recent('vw_oil_temperature', 6) or 0) < 80 or (recent('coolant', 3) or 0) < 80: continue
        if speed == 0 and rpm < 950 and pedal == 0:
            trims['idle_'+key].append(e['value'])
        elif speed >= 20 and pedal > 0:
            trims['moving_'+key].append(e['value'])
    cylinders = []
    for cyl in range(1, 5):
        rows = channels.get('m6_misfires_'+str(cyl), [])
        if not rows:
            cylinders.append(None)
            continue
        increases = [{'change': b['value']-a['value'], 'from': a['timestamp_utc'], 'to': b['timestamp_utc']}
                     for a,b in zip(rows, rows[1:]) if b['value']>a['value']]
        cylinders.append({'last': rows[-1]['value'], 'largest_rise': max(increases, key=lambda r:r['change'], default=None),
                          'decreased': any(b['value']<a['value'] for a,b in zip(rows, rows[1:]))})
    low = channels.get('vw_low_fuel_actual', [])
    return {'trims': {k: {'n':len(v), 'median_pct':round(median(v), 2)} for k,v in trims.items()},
            'cycle_monitors': cylinders,
            'low_side_fixed': len(low)>=3 and all(abs(e['value']-6.666)<.0005 for e in low)}


def sampling_context(parsed, channels):
    rows = channels.get('speed', [])
    gaps = [round(b['elapsed_mono_s']-a['elapsed_mono_s'], 3)
            for a,b in zip(rows, rows[1:]) if round(b['elapsed_mono_s']-a['elapsed_mono_s'],3)>1]
    def edge(e):
        return {'utc': e['timestamp_utc'], 'kmh':e['value']}
    return {'speed_gaps':len(gaps), 'longest_speed_gap_s':max(gaps,default=0),
            'first':edge(rows[0]) if rows else None, 'last':edge(rows[-1]) if rows else None,
            'reduced':parsed.get('reduced_sampling',False), 'peak_queued':parsed.get('peak_queued',0)}


def between_files(items):
    # A clock gap at two moving edges can also be an intentional pause.
    # Retain both original session IDs and do not join or extrapolate.
    boundaries=[]
    for a,b in zip(items,items[1:]):
        left, right = a['sampling']['last'], b['sampling']['first']
        if not left or not right: continue
        gap=round((datetime.fromisoformat(right['utc'])-datetime.fromisoformat(left['utc'])).total_seconds(),3)
        same=bool(a['drive_id'] and a['drive_id']==b['drive_id'])
        if 1 < gap <= 600 and (same or (left['kmh']>0 and right['kmh']>0)):
            boundaries.append({'previous':a['session_id'], 'next':b['session_id'], 'seconds':gap,
                               'same_drive_id':same, 'from':left['utc'], 'to':right['utc']})
    return boundaries


def analyze(parsed):
    events = parsed['events']
    channels = defaultdict(list)
    for e in events:
        channels[e['channel']].append(e)
    metrics = {}
    for key, rows in channels.items():
        gaps = [b['elapsed_mono_s']-a['elapsed_mono_s'] for a,b in zip(rows, rows[1:])]
        duration = rows[-1]['elapsed_mono_s']-rows[0]['elapsed_mono_s']
        metrics[key] = {'samples':len(rows), 'average_hz': (len(rows)-1)/duration if duration else 0,
                        'longest_gap_s':max(gaps, default=0),
                        'gaps_over_second':sum(round(g,3)>1 for g in gaps) if key in ('rpm','speed') else 0}
    # Conservative one-second observations. Missing data is never forward-filled
    # beyond its channel-specific freshness budget. Segment boundaries do not count.
    # Reject every interval crossing a known speed or RPM hole, including
    # short holes where both integer-second snapshots might look fresh.
    blocked = set()
    for key in ('speed','rpm'):
        rows = channels.get(key, [])
        for a,b in zip(rows,rows[1:]):
            left,right = a['elapsed_mono_s'],b['elapsed_mono_s']
            if round(right-left,3)>1:
                blocked.update(range(math.floor(left)+1, math.ceil(right)+1))
    state, seconds = {}, {}
    position = 0
    start, end = events[0]['elapsed_mono_s'], events[-1]['elapsed_mono_s']
    for t in range(math.ceil(start), math.floor(end)+1):
        while position < len(events) and events[position]['elapsed_mono_s'] <= t:
            e = events[position]; state[e['channel']] = e; position += 1
        def fresh(key, age):
            e = state.get(key)
            return e['value'] if e and t-e['elapsed_mono_s'] <= age and isinstance(e['value'], (int,float)) else None
        rpm, speed = fresh('rpm',1), fresh('speed',1)
        oil, coolant = fresh('vw_oil_temperature',15), fresh('coolant',6)
        if rpm is None or speed is None or rpm < 500: continue
        seconds[t] = {'speed':speed, 'warm': oil is not None and coolant is not None and oil>=80 and coolant>=80}
    totals = {k:0 for k in TARGETS}
    # Count intervals, not points; require both endpoints of each second.
    for t, row in seconds.items():
        if t-1 not in seconds or t in blocked: continue
        if row['warm'] and seconds[t-1]['warm']:
            totals['warm_operation'] += 1
            if row['speed']==0 and seconds[t-1]['speed']==0: totals['warm_idle'] += 1
            window = [seconds.get(s) for s in range(t-10,t+1)]
            if all(x and x['warm'] and x['speed']>=20 for x in window) and blocked.isdisjoint(range(t-9,t+1)):
                speeds = [x['speed'] for x in window]
                if max(speeds)-min(speeds)<=5: totals['warm_cruise'] += 1
    # Non-overlapping windows prevent double-counting stop-and-go time.
    for t in range(math.ceil(start), math.floor(end)-59,60):
        window = [seconds.get(s) for s in range(t,t+61)]
        if not all(window) or not blocked.isdisjoint(range(t+1,t+61)): continue
        speeds = [x['speed'] for x in window]
        transitions = sum((a==0)!=(b==0) for a,b in zip(speeds,speeds[1:]))
        if transitions>=3 and sum(v==0 for v in speeds)>=6 and sum(v>=5 for v in speeds)>=10:
            totals['stop_go'] += 60
    reasons=[]
    if parsed['demo']: reasons.append('Simulation')
    if not parsed['complete']: reasons.append('Recording did not finish and drain cleanly')
    if parsed['missing']: reasons.append('Missing samples')
    if not parsed['software_matched']: reasons.append('ECU software not matched')
    if parsed['header'].get('campaign',CAMPAIGN)!=CAMPAIGN: reasons.append('Different calibration campaign')
    return {'session_id':parsed['header']['id'], 'sha256':parsed['sha256'], 'stream':parsed['stream'],
            'start':events[0]['timestamp_utc'], 'end':events[-1]['timestamp_utc'],
            'eligible':not reasons,'reasons':reasons, 'seconds':totals, 'channels':metrics,
            'drive_id':parsed['header'].get('drive_id'), 'segment_index':parsed['header'].get('segment_index'),
            'legacy_campaign':'campaign' not in parsed['header'],
            'extra':drive_coverage.segment(channels,start,end,blocked) if not reasons else None,
            'sampling':sampling_context(parsed,channels), 'diagnostics':diagnostic_context(events,channels),
            'samples':len(events), 'missing':parsed['missing'], 'duplicates':parsed['duplicates']}

def report(summaries, errors=()):
    accepted=[]; excluded=[]; seen_hash=set(); seen_sessions=set(); ranges=defaultdict(list)
    revisions=defaultdict(set)
    for s in summaries: revisions[s['session_id']].add(s['sha256'])
    for item in sorted(summaries,key=lambda s:s['start']):
        if item['sha256'] in seen_hash: continue
        seen_hash.add(item['sha256'])
        if len(revisions[item['session_id']])>1:
            excluded.append(item | {'reasons':['Conflicting revision of an existing session']}); continue
        seen_sessions.add(item['session_id'])
        overlaps = any(item['start']<=b and item['end']>=a for a,b in ranges[item['stream']])
        ranges[item['stream']].append((item['start'],item['end']))
        if not item['eligible'] or overlaps:
            excluded.append(item | {'reasons':item['reasons']+(['Overlapping adapter stream'] if overlaps else [])}); continue
        accepted.append(item)
    totals={key:sum(s['seconds'][key] for s in accepted)/60 for key in TARGETS}
    plan=drive_coverage.plan(accepted,TARGETS)
    boundaries=between_files(accepted)
    notes=[]
    legacy=sum(s.get('legacy_campaign',False) for s in accepted)
    if legacy: notes.append(f'{legacy} older files have no campaign tag and are assumed to be Unitronic baseline. Verify their source before comparisons.')
    if boundaries:
        longest=max(b['seconds'] for b in boundaries)
        notes.append(f'Possible gaps between recordings over 1 s: {len(boundaries)}. Longest {longest:.1f} s. Separate starts can also cause this.')
    holes=sum(s['sampling']['speed_gaps'] for s in accepted)
    reduced=sum(s['sampling']['reduced'] for s in accepted)
    if holes or reduced:
        notes.append(f'{holes} speed gaps over 1 s within files. {reduced} files flagged reduced sampling. Packet loss is checked separately.')
    for s in reversed(accepted):
        d=s['diagnostics']
        if all(d['cycle_monitors']):
            values=' / '.join(str(int(c['last'])) for c in d['cycle_monitors'])
            notes.append(f'Latest complete set of cylinder monitors 1–4: {values}. Cycle results cannot pinpoint individual events. Check pending faults while parked.')
            break
    for s in reversed(accepted):
        trims=s['diagnostics']['trims']
        if all(trims.get(k,{}).get('n',0)>=3 for k in ('idle_long_trim','moving_long_trim')):
            idle,moving=(trims[k]['median_pct'] for k in ('idle_long_trim','moving_long_trim'))
            notes.append(f'Latest segment with both warm conditions. Median long-term trim at idle {idle:+.1f}%, moving with pedal input {moving:+.1f}%. Compare across drives before diagnosing.')
            break
    if any(s['diagnostics']['low_side_fixed'] for s in accepted):
        notes.append('The repeated 6.666 low-side value is unavailable for fuel-pressure assessment. Raw readings are retained.')
    notes += [
        'These provisional targets describe baseline coverage only. No tune-ready score is produced.',
        'Likely shifts use raw gear codes and RPM relative to speed. Review gear changes and torque interventions separately.',
        'Controlled full-load testing and calibration review remain separate. No high-load driving quota.',
        'Low-pressure fuel, wastegate direction and live misfire interpretation remain unverified.',
        'This campaign is for the current Unitronic baseline. Do not mix future stock/custom tunes into it.',
        'File rollover pauses collection briefly. Segment boundaries and stale periods receive no coverage credit.',
    ]
    # Earlier phone builds can still show event goals through review notes.
    for group in plan['groups'][1:3]:
        notes.append(group['label']+' · '+', '.join(
            f"{r['label']} {r['value']}/{r['goal']}" for r in group['rows']))
    if errors: notes.append(f'{len(errors)} source file(s) could not be analyzed; retained for retry.')
    critical=('rpm','speed','vw_lambda_actual','vw_rail_actual','vw_boost_actual')
    for key in critical:
        maximum=max((s['channels'].get(key,{}).get('longest_gap_s',0) for s in accepted),default=0)
        if maximum>1: notes.append(f'{key}: acquisition gaps up to {maximum:.2f} seconds need review.')
    for item in excluded[:3]: notes.append('Excluded segment: '+', '.join(item['reasons']))
    return {'schema':1, 'campaign':CAMPAIGN, 'vehicle_profile':'jetta-gli',
            'generated_utc':datetime.now(timezone.utc).isoformat(),
            'accepted_recordings':len(accepted), 'excluded_recordings':len(excluded)+len(errors),
            'items':[{'id':k,'label':label,'achieved_minutes':round(totals[k],2),'target_minutes':target,'detail':detail} for k,(label,target,detail) in TARGETS.items()],
            'review_notes':notes, 'possible_gaps':boundaries[-30:], 'plan':plan,
            'recordings':[{k:s[k] for k in ('session_id','samples','missing','duplicates','reasons','sampling')}
                          for s in sorted(accepted+excluded,key=lambda s:s['start'])[-100:]]}

def cycle(source, cache_path):
    source, cache_path = Path(source), Path(cache_path)
    cache_path.parent.mkdir(parents=True,exist_ok=True)
    if not source.is_dir(): raise FileNotFoundError('Drive log folder unavailable')
    try: cache=json.loads(cache_path.read_text(encoding='utf-8'))
    except (OSError,ValueError): cache={}
    summaries=[]; errors=[]; current={}
    for file in sorted(source.glob('*.wattune')):
        if file.name=='Active.wattune' or file.is_symlink(): continue
        try:
            stat=file.stat(); stamp=f'coverage-5:{stat.st_size}:{stat.st_mtime_ns}'
            if time.time()-stat.st_mtime<5: continue
            if cache.get(file.name,{}).get('stamp')==stamp:
                entry=cache[file.name]
            else:
                with tempfile.TemporaryDirectory(prefix='wattune-coverage-') as temp:
                    copy=Path(temp)/file.name; shutil.copyfile(file,copy)
                    after=file.stat()
                    if (stat.st_size,stat.st_mtime_ns)!=(after.st_size,after.st_mtime_ns): continue
                    entry={'stamp':stamp,'summary':analyze(read_journal(copy))}
            current[file.name]=entry; summaries.append(entry['summary'])
        except (OSError,ValueError,KeyError,TypeError) as e: errors.append({'file':file.name,'message':str(e)})
    cache_path.write_text(json.dumps(current),encoding='utf-8')
    result=report(summaries,errors)
    # The phone must create this exact file through Drive first, so drive.file
    # permission can read it. Update in place to preserve its cloud file ID.
    target=source/REPORT_NAME
    if target.is_file() and not target.is_symlink():
        payload=json.dumps(result,allow_nan=False,indent=2).encode('utf-8')
        if len(payload)>262144: raise ValueError('Coverage report exceeds phone limit')
        old=target.read_bytes()
        try: previous=json.loads(old)
        except ValueError: previous={}
        if {k:v for k,v in previous.items() if k!='generated_utc'} != {k:v for k,v in result.items() if k!='generated_utc'}:
            with target.open('r+b') as handle: handle.write(payload);handle.truncate();handle.flush();os.fsync(handle.fileno())
        else: result=previous
    status={'report':result,'errors':errors,'waiting_for_phone_report_file':not target.is_file()}
    cache_path.with_name('coverage-status.json').write_text(json.dumps(status,indent=2),encoding='utf-8')
    return status

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config',type=Path,default=Path(__file__).with_name('drive-sync.json'))
    parser.add_argument('--watch',action='store_true');args=parser.parse_args()
    # Hold one process lock for the watcher; manual one-shot analysis is separate.
    lock=None
    if args.watch and os.name=='nt':
        import msvcrt
        directory=args.config.resolve().parent/'analysis-state';directory.mkdir(exist_ok=True)
        lock=(directory/'coverage.lock').open('a+b');lock.write(b'0');lock.flush();lock.seek(0)
        try: msvcrt.locking(lock.fileno(),msvcrt.LK_NBLCK,1)
        except OSError: return
    while True:
        try:
            config=json.loads(args.config.read_text())
            if not config.get('enabled'): return
            status=cycle(config['source'],args.config.parent/'analysis-state'/'coverage-cache.json')
            if not args.watch: print(json.dumps({k:v for k,v in status.items() if k!='report'}))
        except (OSError,ValueError) as e:
            if not args.watch: raise
            path=args.config.parent/'analysis-state';path.mkdir(exist_ok=True)
            (path/'coverage-status.json').write_text(json.dumps({'error':str(e)}))
        if not args.watch:return
        time.sleep(30)

if __name__=='__main__': main()
