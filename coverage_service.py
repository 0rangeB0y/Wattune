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
import os
from pathlib import Path
import shutil
import tempfile
import time

from import_recording import read_journal

CAMPAIGN = 'unitronic-baseline-v1'
REPORT_NAME = 'Wattune-coverage-v1.json'
TARGETS = {
    'warm_idle': ('Fully warm idle', 5, 'Oil and coolant at least 80 C; stationary with engine running.'),
    'warm_cruise': ('Fully warm steady driving', 20, 'Moving at 20+ km/h with speed varying by no more than 5 km/h across a full 10-second window.'),
    'stop_go': ('Stop-and-go operation', 15, 'Complete 60-second windows with repeated transitions between stationary and moving. No stale speed samples.'),
    'warm_operation': ('Fully warm operation', 30, 'Oil and coolant at least 80 C. A provisional baseline collection target, not a mechanical safety threshold.'),
}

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
                        'longest_gap_s':max(gaps, default=0)}
    # Conservative one-second observations. Missing data is never forward-filled
    # beyond its channel-specific freshness budget. Segment boundaries do not count.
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
        if t-1 not in seconds: continue
        if row['warm'] and seconds[t-1]['warm']:
            totals['warm_operation'] += 1
            if row['speed']==0 and seconds[t-1]['speed']==0: totals['warm_idle'] += 1
            window = [seconds.get(s) for s in range(t-10,t+1)]
            if all(x and x['warm'] and x['speed']>=20 for x in window):
                speeds = [x['speed'] for x in window]
                if max(speeds)-min(speeds)<=5: totals['warm_cruise'] += 1
    # Non-overlapping windows prevent double-counting stop-and-go time.
    for t in range(math.ceil(start), math.floor(end)-59,60):
        window = [seconds.get(s) for s in range(t,t+61)]
        if not all(window): continue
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
    notes=[
        'These provisional targets describe baseline coverage only. No tune-ready score is produced.',
        'Cold-start/warm-up cycles, moderate acceleration and gear-change behavior still need human review.',
        'Higher-load coverage requires a separate closed-course test plan and human review; no automatic pull quota.',
        'Low-pressure fuel, wastegate direction and live misfire interpretation remain unverified.',
        'This campaign is for the current Unitronic baseline. Do not mix future stock/custom tunes into it.',
        'File rollover pauses collection briefly. Segment boundaries and stale periods receive no coverage credit.',
    ]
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
            'review_notes':notes, 'recordings':[{k:s[k] for k in ('session_id','samples','missing','duplicates','reasons')} for s in (accepted+excluded)[-100:]]}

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
            stat=file.stat(); stamp=f'{stat.st_size}:{stat.st_mtime_ns}'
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
