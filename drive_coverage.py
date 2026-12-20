"""Read-only coverage estimates. All intervals use the adapter clock within a file."""
from bisect import bisect_right
from collections import Counter
from datetime import datetime
from math import ceil, floor, isfinite

# These bins describe observations only. MAP is a proxy for load.
RPM = [1500, 2500, 3500, 4500, 5500]
MAP = [80, 120, 160, 200]
PAIR = {
    'boost': ('vw_boost_target', 'vw_boost_actual'),
    'fuel': ('vw_rail_target', 'vw_rail_actual', 'vw_lambda_target', 'vw_lambda_actual'),
    'timing': ('vw_ignition_average', 'vw_knock_1', 'vw_knock_2', 'vw_knock_3', 'vw_knock_4'),
}
TEMP = {'vw_oil_temperature': 6, 'coolant': 3}
FAST = ('speed', 'rpm', 'vw_manifold_actual') + sum(PAIR.values(), ())


def _cursor(rows, age, nearest=False):
    """Advance once over a sorted channel. Future observations only for nearest pairs."""
    pos = -1
    def read(t):
        nonlocal pos
        while pos+1 < len(rows) and rows[pos+1]['elapsed_mono_s'] <= t:
            pos += 1
        i = pos
        if nearest and i+1 < len(rows) and (i < 0 or
                rows[i+1]['elapsed_mono_s']-t < t-rows[i]['elapsed_mono_s']):
            i += 1
        if i >= 0 and abs(t-rows[i]['elapsed_mono_s']) <= age+1e-7:
            value = rows[i]['value']
            if isinstance(value, (int, float)) and isfinite(value):
                return value
        return None
    return read


def _paired(channels):
    """Dwell between adjacent pedal samples, with both endpoints confirmed."""
    readers = {key:_cursor(channels.get(key, ()), .100, True) for key in FAST}
    readers.update({key:_cursor(channels.get(key, ()), age) for key,age in TEMP.items()})
    matrix = [0]*30
    ms = Counter()
    previous = None
    # Keyed by whole second to require sustained synchronized evidence for repeats.
    paired_ms = Counter()
    for row in channels.get('vw_pedal', ()):
        t = row['elapsed_mono_s']
        data = {k:r(t) for k,r in readers.items()}
        if ((data['rpm'] or 0)<500 or data['speed'] is None or
                not all((data[k] or 0)>=80 for k in TEMP)):
            previous = None
            continue
        flags = {k for k,keys in PAIR.items() if all(data[name] is not None for name in keys)}
        complete = len(flags)==len(PAIR) and data['vw_manifold_actual'] is not None
        if 15<=row['value']<=60 and data['speed']>=10:
            flags.update({'moving_'+key for key in flags})
        if complete:
            flags.add('aligned')
            if row['value']>=90: flags.add('high_pedal')
            if data['vw_manifold_actual']>=200: flags.add('high_map')
        tick = round(t*1000)
        if previous:
            start, old, prior = previous
            delta = tick-start
            if 0 < delta <= 200:
                both = prior & flags
                for key in both: ms[key] += delta
                if 'aligned' in both:
                    rpm = (data['rpm']+old['rpm'])/2
                    pressure = (data['vw_manifold_actual']+old['vw_manifold_actual'])/2
                    matrix[bisect_right(RPM,rpm)*5+bisect_right(MAP,pressure)] += delta
                    # Split only the duration of a witnessed interval at integer boundaries.
                    edge = min(tick, (start//1000+1)*1000)
                    paired_ms[start//1000] += edge-start
                    if tick>edge: paired_ms[tick//1000] += tick-edge
        previous = (tick,data,flags)
    return ms, matrix, paired_ms


def segment(channels, start, end, blocked):
    ms, matrix, paired = _paired(channels)
    ages = {'rpm':1, 'speed':1, **TEMP, 'ambient':6, 'intake':3, 'vw_pedal':.3,
            'vw_gear_code':1.4, 'vw_manifold_actual':.3, 'vw_torque_target':1.4,
            'vw_torque_actual':1.4, 'vw_wastegate_actual':1.4, 'vw_wastegate_target':1.4,
            'short_trim':3,'long_trim':6}
    readers = {k:_cursor(channels.get(k,()), age) for k,age in ages.items()}
    result, bands, repeats = Counter(), Counter(), Counter()
    history, markers = [], []
    heat_seconds = 0
    locked = set()
    for t in range(ceil(start),floor(end)+1):
        s = {k:r(t) for k,r in readers.items()}
        if t in blocked or s['rpm'] is None or s['speed'] is None:
            history.clear()
            heat_seconds = 0
            locked.clear()
            if not markers or markers[-1]!='break': markers.append('break')
            if s['rpm'] is None or s['speed'] is None: continue
        s['warm'] = s['rpm']>=500 and all((s[k] or 0)>=80 for k in TEMP)
        s['cold'] = s['rpm']>=500 and all(s[k] is not None and -40<=s[k]<=40 for k in TEMP)
        s['soak'] = (s['warm'] and s['speed']==0 and s['rpm']<950 and s['ambient'] is not None and
                     s['intake'] is not None and s['intake']-s['ambient']>=15)
        history.append(s)
        history = history[-6:]
        if s['rpm']==0:
            if not markers or markers[-1]!='break': markers.append('break')
        elif s['warm'] and (not markers or markers[-1]!='warm'):
            markers.append('warm')
        if len(history)>=4:
            a,b,c,d = history[-4:]
            # A one-second snapshot may catch the starter turning the engine.
            # Require zero RPM, up to two cranking samples, then three running
            # samples. Never cross a motion event, known gap or file boundary.
            for i in range(len(history)-4, -1, -1):
                prior = history[i]
                if prior['speed'] != 0 or not 0 <= prior['rpm'] < 500:
                    break
                if prior['rpm'] == 0:
                    if all(x['speed']==0 for x in (b,c,d)):
                        if all(x['cold'] for x in (b,c,d)): result['cold_starts'] += 1
                        if all(x['warm'] for x in (b,c,d)): result['hot_starts'] += 1
                    break
            if all(x['cold'] for x in (b,c,d)) and (not markers or markers[-1]!='cold'):
                markers.append('cold')
        if len(history)<2: continue
        prev = history[-2]
        if not s['warm'] or not prev['warm']:
            locked.clear()
            heat_seconds = 0
            continue
        if prev['soak'] and s['soak']:
            heat_seconds += 1
            if heat_seconds==20: result['hot_idle'] += 1
        else: heat_seconds = 0
        if min(s['speed'],prev['speed'])>=20 and s['ambient'] is not None and -40<=s['ambient']<=60:
            bands[str(floor(s['ambient']/10))] += 1
        for key,pair in [('torque',('vw_torque_actual','vw_torque_target')),
                         ('wastegate',('vw_wastegate_actual','vw_wastegate_target'))]:
            if all(x[k] is not None for k in pair for x in (prev,s)): result[key] += 1
        if all(x[k] is not None for k in ('short_trim','long_trim','vw_pedal') for x in (prev,s)):
            if all(x['speed']==0 and x['rpm']<950 and x['vw_pedal']==0 for x in (prev,s)):
                result['trim_idle'] += 1
            if all(x['speed']>=20 and x['vw_pedal']>0 for x in (prev,s)):
                result['trim_move'] += 1
        if len(history)<4 or not all(x['warm'] for x in history[-4:]): continue
        window = history[-4:]
        moving = all(x['speed']>=10 for x in window)
        moderate = moving and all(x['vw_pedal'] is not None and 15<=x['vw_pedal']<=60 for x in window)
        lift = moving and all(x['vw_pedal'] is not None and x['vw_pedal']<=1 and x['rpm']>=1100 for x in window)
        if not moderate: locked.discard('accel')
        if not lift: locked.discard('lift')
        if moderate and d['speed']-a['speed']>=5 and 'accel' not in locked:
            result['accel'] += 1
            locked.add('accel')
            if all(paired[j]>=800 for j in range(t-3,t)) and all(x['vw_manifold_actual'] is not None for x in window):
                bucket = (int(sum(x['rpm'] for x in window)/4000),
                          int(sum(x['vw_manifold_actual'] for x in window)/160))
                repeats['%d/%d'%bucket] += 1
        if lift and a['speed']-d['speed']>=5 and 'lift' not in locked:
            result['lift'] += 1
            locked.add('lift')
        # Require two stable readings each side and corroboration from RPM/speed.
        if moving and all(x['vw_gear_code'] is not None for x in window):
            if a['vw_gear_code']==b['vw_gear_code']!=c['vw_gear_code']==d['vw_gear_code']:
                ratios = [x['rpm']/x['speed'] for x in window]
                if (abs(ratios[0]/ratios[1]-1)<.08 and abs(ratios[2]/ratios[3]-1)<.08
                        and abs(ratios[0]/ratios[3]-1)>.12):
                    result['shifts'] += 1
    # Quantify monitor observations. ECU counters can reset and must never be summed.
    samples = [len(channels.get('m6_misfires_'+str(i), ())) for i in range(1,5)]
    result['cylinder_reads'] = min(samples)
    return {'counts':dict(result), 'bands':dict(bands), 'repeats':dict(repeats),
            'markers':markers, 'ms':dict(ms), 'matrix':matrix}

def _warmups(accepted):
    cold = False
    count = 0
    previous = None
    for s in accepted:
        connected = False
        if previous and previous.get('drive_id') and previous['drive_id']==s.get('drive_id'):
            gap = (datetime.fromisoformat(s['start'])-datetime.fromisoformat(previous['end'])).total_seconds()
            index = s.get('segment_index')
            connected = (isinstance(index,int) and previous.get('segment_index')==index-1 and 0<=gap<=2)
        if not connected: cold = False
        for marker in s['extra']['markers']:
            if marker=='cold': cold = True
            if marker=='warm' and cold: count += 1
            if marker in ('warm','break'): cold = False
        previous = s
    return count


def plan(accepted, targets):
    """Estimate evidence, never calibration safety. Only deduplicated eligible data enters."""
    values, bands, buckets, ms = Counter(), Counter(), Counter(), Counter()
    grid = [0]*30
    for s in accepted:
        e = s['extra']
        values.update(s['seconds'])
        values.update(e['counts'])
        bands.update(e['bands'])
        buckets.update(e['repeats'])
        ms.update(e['ms'])
        for i,n in enumerate(e['matrix']): grid[i]+=n
    values['warmups'] = _warmups(accepted)
    values['weather'] = sum(n>=600 for n in bands.values())
    values['repeat'] = sum(n>=3 for n in buckets.values())
    values['reduced'] = sum(s['sampling']['reduced'] for s in accepted)
    for channel in ('speed','rpm','vw_lambda_actual'):
        # Sample-weighted by time over observed channel spans, including pauses.
        samples = [s['channels'][channel] for s in accepted if
                   s['channels'].get(channel,{}).get('average_hz',0)>0]
        elapsed = sum((x['samples']-1)/x['average_hz'] for x in samples)
        if elapsed:
            values[channel+'_rate'] = round(sum(x['samples']-1 for x in samples)/elapsed,1)
    values['fixed_pressure'] = sum(s['diagnostics']['low_side_fixed'] for s in accepted)
    values['holes'] = sum(s['sampling']['speed_gaps'] for s in accepted)
    values['rpm_holes'] = sum(s['channels'].get('rpm',{}).get('gaps_over_second',0) for s in accepted)
    for key,n in ms.items(): values[key] = n/1000
    def row(key,label,unit,target,detail):
        return {'id':key,'label':label,'unit':unit,'value':values[key],'goal':target,'detail':detail}
    def duration(key,label,minutes,detail):
        return row(key,label,'seconds',minutes*60 if minutes is not None else None,detail)
    def count(key,label,goal,detail):
        return row(key,label,'count',goal,detail)
    normal = [duration(k,*v) for k,v in targets.items()]
    starts = [
        count('cold_starts','Cold starts',3,'Start logging before a normal start. Stay parked through zero RPM, up to two seconds of cranking and three running readings with oil and coolant at or below 40°C.'),
        count('warmups','Cold to fully warm',2,'Both temperatures rise from 40°C or less to 80°C or more during one drive. A cold recording already in progress can qualify. Stops of the engine and data gaps break the observation.'),
        count('hot_starts','Warm restarts',3,'A stationary zero RPM reading, up to two seconds of cranking and three parked running readings with both temperatures at least 80°C. Only count naturally occurring restarts.'),
        count('weather','Outside temperature ranges',2,'Ten minutes of warm travel at 20 km/h or more in each of two different 10°C ambient bands. Seasonal context can wait.'),
        count('hot_idle','Elevated intake temperature at idle',2,'Separate warm stops below 950 rpm for at least 20 seconds with intake air 15°C or more above ambient. A heat soak indicator only. No extra idling needed.'),
    ]
    transitions = [
        count('accel','Moderate acceleration',12,'Three warm seconds at 10 km/h or more with 15–60% pedal and at least 5 km/h gained. One event per continuous pedal interval.'),
        count('lift','Lift-off deceleration',12,'Three warm seconds losing at least 5 km/h above 1,100 rpm with the pedal released. Braking and engine braking cannot be separated.'),
        count('shifts','Likely gear changes',15,'A stable raw gear code on each side and a change of over 12% in the RPM to road speed ratio. An estimate for a manual car. Actual gear numbers are unverified.'),
        count('repeat','Repeated acceleration conditions',2,'Groups of at least three separate moderate events in the same 1,000 rpm and 40 kPa bands. At least 0.8 s of aligned channels per second. A comparison opportunity only.'),
    ]
    signals = [
        duration('aligned','All critical channels together',20,'Warm pedal samples paired within 100 ms to speed, RPM, manifold pressure, boost, fueling, timing and four knock channels. Gaps over 200 ms are excluded.'),
        duration('moving_boost','Boost request and response',5,'Warm travel at 10 km/h or more with 15–60% pedal and aligned requested and actual charge pressure.'),
        duration('moving_fuel','Lambda and high-pressure rail',5,'Warm travel at 10 km/h or more with 15–60% pedal and aligned targets and actual values for lambda and rail pressure. Excludes the low-side signal.'),
        duration('moving_timing','Ignition and four knock channels',5,'Warm travel at 10 km/h or more with 15–60% pedal and VW average timing plus all four cylinder corrections. Review values separately.'),
        duration('torque','Torque requests and estimates',10,'Warm time with both torque signals at their slower rate. Their reference points are unverified, so differences cannot identify an intervention.'),
        duration('wastegate','Wastegate command and position',10,'Warm time with both signals refreshed within 1.4 seconds. Actuator direction still requires verification.'),
        duration('high_pedal','Observed pedal at 90% or higher',None,'Aligned warm observations only. No driving target. Full-load validation belongs in a controlled test.'),
        duration('high_map','Observed manifold pressure at 200+ kPa',None,'Absolute manifold pressure at both ends of aligned warm intervals. This is a descriptive band, not a pressure target.'),
    ]
    health = [
        duration('trim_idle','Fuel trims at warm idle',3,'Both short and long trims available at zero speed, below 950 rpm with pedal released. Review values separately.'),
        duration('trim_move','Fuel trims during warm travel',10,'Both trims available at 20 km/h or more with pedal input. Look for repeat patterns alongside idle results.'),
        count('cylinder_reads','Cylinder monitor observations',None,'Sum of the least-sampled cylinder in each file. These are monitor reads, not misfire counts. Review cycle results and pending faults.'),
        count('holes','Speed gaps over one second',None,'Gaps within included files on the adapter clock. Possible gaps between files appear under review.'),
        count('rpm_holes','RPM gaps over one second',None,'Within-file gaps in standard RPM. These can occur even if every speed sample arrived.'),
        count('reduced','Files with reduced sampling',None,'The A0 reported a backlog or reduced sampling. Only intervals with fresh required channels earn credit.'),
        count('fixed_pressure','Files with fixed low-side pressure',None,'All three or more low-side readings were 6.666 in each flagged file. Treat the signal as unavailable.'),
    ]
    for key,label in [('rpm','RPM'),('speed','Speed'),('vw_lambda_actual','Actual lambda')]:
        name = key+'_rate'
        if name in values:
            health.append(row(name,label+' sample rate','hz',None,'Average over measured channel spans including internal gaps. Averages can hide pauses.'))
    return {'version':1, 'groups':[
        {'id':key,'label':label,'rows':rows} for key,label,rows in [
            ('normal','Everyday driving',normal), ('temperature','Starts and temperature',starts),
            ('changes','Acceleration and shifts',transitions), ('signals','Performance data',signals),
            ('health','Health and data quality',health)]],
            'matrix_ms':grid, 'rpm_edges': RPM, 'map_edges':MAP}
