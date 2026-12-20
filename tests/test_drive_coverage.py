import copy
import json
import unittest
from datetime import datetime, timedelta, timezone
from coverage_service import analyze, report
from drive_coverage import FAST
from test_coverage import recording


def profile(duration=20, speed=lambda t: 30, rpm=lambda t: 1800, temp=lambda t: 85,
            pedal=lambda t: 30, gear=lambda t: 2, pressure=110, interval=1):
    rec=recording(0)
    rec['events']=[]
    start=datetime(2026,12,1,tzinfo=timezone.utc)
    for i in range(round(duration/interval)+1):
        t=round(i*interval,3)
        values={k:1 for k in FAST}
        values.update(rpm=rpm(t),speed=speed(t),coolant=temp(t),vw_oil_temperature=temp(t),
                      vw_pedal=pedal(t),vw_manifold_actual=pressure,vw_gear_code=gear(t),
                      ambient=14,intake=31,long_trim=4,short_trim=-2)
        for key,v in values.items():
            rec['events'].append(dict(channel=key,value=v,elapsed_mono_s=t,
                timestamp_utc=(start+timedelta(seconds=t)).isoformat()))
    return rec


def metrics(*segments):
    result=report(list(segments))
    return {item['id']:item for g in result['plan']['groups'] for item in g['rows']}


class DrivingTests(unittest.TestCase):
    def test_cranking_between_zero_and_three_running_samples(self):
        def starts(rpms, temp=5, move=None, gap=None):
            p=profile(len(rpms)-1, rpm=lambda t:rpms[int(t)],
                      speed=lambda t:1 if t==move else 0, temp=lambda t:temp)
            if gap is not None:
                p['events']=[e for e in p['events'] if e['elapsed_mono_s']!=gap]
            m=metrics(analyze(p))
            return m['cold_starts']['value'], m['hot_starts']['value']
        ny=[0,0,193,1999.75,1400,1200,950,850]
        self.assertEqual(starts(ny),(1,0))
        self.assertEqual(starts([0,193,225,900,850,800],85),(0,1))
        self.assertEqual(starts(ny+ny),(2,0))
        for rpms in (ny[2:],ny[:5],[0,110,150,185,900,800,800],[0,180,0,0,190]):
            self.assertEqual(starts(rpms),(0,0))
        for option in (dict(move=2),dict(move=4),dict(gap=2),dict(temp=56)):
            self.assertEqual(starts(ny,**option),(0,0))

    def test_start_is_observed_not_assumed(self):
        p=profile(speed=lambda t:0,rpm=lambda t:0 if t<2 else 850,temp=lambda t:20 if t<10 else 85)
        m=metrics(analyze(p))
        self.assertEqual(m['cold_starts']['value'],1)
        self.assertEqual(m['warmups']['value'],1)
        self.assertEqual(m['hot_starts']['value'],0)
        p=profile(speed=lambda t:0,rpm=lambda t:0 if t<2 else 850)
        self.assertEqual(metrics(analyze(p))['hot_starts']['value'],1)
        self.assertEqual(metrics(analyze(profile(speed=lambda t:0)))['hot_starts']['value'],0)

    def test_warmup_can_follow_short_rollover_but_never_stitches_other_drives(self):
        early=analyze(profile(10,temp=lambda t:10))
        late=analyze(profile(10))
        early.update(drive_id='one',segment_index=1)
        late.update(session_id='two',sha256='new',stream=55,drive_id='one',segment_index=2,
                    start='2026-12-01T00:00:11+00:00',end='2026-12-01T00:00:21+00:00')
        self.assertEqual(metrics(early,late)['warmups']['value'],1)
        self.assertEqual(metrics(early,late)['warm_operation']['value'],10)
        for field,value in [('segment_index',3),('drive_id','two'),('start','2026-12-01T00:00:14+00:00')]:
            self.assertEqual(metrics(early,late|{field:value})['warmups']['value'],0)
        p=profile(temp=lambda t:10 if t<6 else 85)
        p['events']=[e for e in p['events'] if e['elapsed_mono_s']!=5]
        self.assertEqual(metrics(analyze(p))['warmups']['value'],0)

    def test_moderate_acceleration_lift_and_shift_debounce(self):
        p=profile(speed=lambda t:20+2*t if t<10 else 60-2*t,pedal=lambda t:25 if t<10 else 0)
        m=metrics(analyze(p))
        self.assertEqual([m[k]['value'] for k in ('accel','lift','repeat')],[1,1,0])
        q=profile(10,gear=lambda t:2 if t<5 else 3)
        self.assertEqual(metrics(analyze(q))['shifts']['value'],0)
        q=profile(10,gear=lambda t:2 if t<5 else 3,rpm=lambda t:2000 if t<5 else 1450)
        self.assertEqual(metrics(analyze(q))['shifts']['value'],1)
        q=profile(10,pedal=lambda t:95,speed=lambda t:20+2*t)
        self.assertEqual(metrics(analyze(q))['accel']['value'],0)

    def test_pairs_require_fresh_data_no_dense_interpolation(self):
        p=profile(10,interval=.1)
        a=analyze(p)
        m=metrics(a)
        self.assertEqual(m['aligned']['value'],10)
        self.assertEqual(m['moving_boost']['value'],10)
        self.assertEqual(m['moving_fuel']['value'],10)
        self.assertEqual(m['moving_timing']['value'],10)
        self.assertEqual(m['rpm_rate']['value'],10)
        self.assertEqual(sum(a['extra']['matrix']),10000)
        self.assertEqual(a['extra']['matrix'][6],10000)
        p['events']=[e for e in p['events'] if e['channel']!='vw_knock_3']
        b=metrics(analyze(p))
        self.assertEqual(b['moving_timing']['value'],0)
        self.assertEqual(b['aligned']['value'],0)
        self.assertEqual(b['moving_fuel']['value'],10)
        slow=metrics(analyze(profile(10,interval=.5)))
        self.assertEqual(slow['aligned']['value'],0)
        self.assertEqual(slow['warm_operation']['value'],10)

    def test_rpm_pause_is_visible_with_uninterrupted_speed(self):
        p=profile(10,interval=.1)
        p['events']=[e for e in p['events'] if e['channel']!='rpm' or not 2<=e['elapsed_mono_s']<=7]
        m=metrics(analyze(p))
        self.assertEqual(m['holes']['value'],0)
        self.assertEqual(m['rpm_holes']['value'],1)
        self.assertLess(m['aligned']['value'],6)

    def test_heat_and_trim_context(self):
        s=analyze(profile(61,speed=lambda t:0,pedal=lambda t:0,rpm=lambda t:850))
        m=metrics(s)
        self.assertEqual(m['hot_idle']['value'],1)
        self.assertEqual(m['trim_idle']['value'],61)
        self.assertEqual(m['trim_move']['value'],0)
        m=metrics(analyze(profile(600)))
        self.assertEqual(m['weather']['value'],1)
        self.assertEqual(m['trim_move']['value'],600)

    def test_open_ended_load_measures_and_exclusions(self):
        p=profile(2,pressure=205,pedal=lambda t:95,interval=.1)
        a=analyze(p)
        m=metrics(a,a)
        for key in ('high_pedal','high_map'):
            self.assertIsNone(m[key]['goal'])
            self.assertEqual(m[key]['value'],2)
        for label in ('demo','missing','complete','software_matched','campaign'):
            q=copy.deepcopy(p)
            if label=='campaign': q['header']['campaign']='future-stock'
            else:q[label]=label in ('demo','missing')
            self.assertEqual(metrics(analyze(q))['aligned']['value'],0)

    def test_comparable_windows_and_report_size(self):
        p=profile(22,interval=.1,pedal=lambda t:25 if int(t)%7<=4 else 0,
                  speed=lambda t:30+2*t)
        a=analyze(p)
        m=metrics(a)
        self.assertEqual(m['repeat']['value'],1)
        self.assertEqual(m['accel']['value'],3)
        r=report([a])
        rows=[row for g in r['plan']['groups'] for row in g['rows']]
        self.assertEqual(len(rows),len(m))
        self.assertEqual(len(r['items']),4)
        self.assertLess(len(json.dumps(r,allow_nan=False)),262144)
        self.assertEqual(sum(r['plan']['matrix_ms']),round(m['aligned']['value']*1000))
        self.assertEqual(len(report([])['plan']['matrix_ms']),30)
