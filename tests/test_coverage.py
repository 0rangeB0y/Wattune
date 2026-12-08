import copy
import tempfile
import unittest
from pathlib import Path
from coverage_service import analyze, report, cycle, REPORT_NAME
from protocol import control

def recording(seconds=130, speed=lambda t:30, warm=True):
    events=[]
    for t in range(seconds+1):
        for k,v in [('rpm',1500 if speed(t) else 800),('speed',speed(t)),('coolant',90 if warm else 30),('vw_oil_temperature',90 if warm else 20)]:
            events.append({'channel':k,'value':v,'elapsed_mono_s':t,'timestamp_utc':f'2026-12-08T12:{t//60:02}:{t%60:02}+00:00'})
    return {'events':events,'demo':False,'complete':True,'missing':0,'duplicates':0,'software_matched':True,
            'header':{'id':'one'},'sha256':'a','stream':1}

class CoverageTests(unittest.TestCase):
    def test_storage_signal_is_stream_scoped_and_bounded(self):
        self.assertEqual(control(8,1,90,version=2).hex(),'0208010000005a000000')
        for stream,percent,version in [(0,90,2),(1,101,2),(1,90,1)]:
            with self.assertRaises(ValueError): control(8,stream,percent,version)
    def test_warm_cruise_counts_intervals_not_samples(self):
        a=analyze(recording())
        self.assertEqual(a['seconds']['warm_operation'],130)
        self.assertEqual(a['seconds']['warm_cruise'],121)
        self.assertEqual(a['seconds']['stop_go'],0)
    def test_cold_and_engine_off_receive_no_warm_credit(self):
        p=recording(warm=False);self.assertEqual(analyze(p)['seconds']['warm_operation'],0)
        for e in p['events']:
            if e['channel']=='rpm':e['value']=0
        self.assertEqual(sum(analyze(p)['seconds'].values()),0)
    def test_stale_speed_is_not_credited(self):
        p=recording();p['events']=[e for e in p['events'] if e['channel']!='speed' or e['elapsed_mono_s']==0]
        self.assertEqual(analyze(p)['seconds']['warm_operation'],1)
    def test_stop_go_requires_repeated_transitions_and_full_window(self):
        p=recording(speed=lambda t:0 if (t//10)%2 else 15)
        self.assertEqual(analyze(p)['seconds']['stop_go'],120)
        p['events']=[e for e in p['events'] if not 25<=e['elapsed_mono_s']<=30]
        self.assertEqual(analyze(p)['seconds']['stop_go'],60)
    def test_simulation_loss_unmatched_and_interruption_excluded(self):
        for key,value in [('demo',True),('missing',1),('software_matched',False),('complete',False)]:
            p=recording();p[key]=value;r=report([analyze(p)])
            self.assertEqual(r['accepted_recordings'],0)
            self.assertTrue(all(x['achieved_minutes']==0 for x in r['items']))
    def test_duplicate_files_and_overlapping_stream_not_double_counted(self):
        a=analyze(recording());b=copy.deepcopy(a);b['sha256']='b';b['session_id']='two'
        r=report([a,a,b]);self.assertEqual(r['accepted_recordings'],1);self.assertEqual(r['excluded_recordings'],1)
    def test_different_campaign_excluded(self):
        p=recording();p['header']['campaign']='stock';self.assertFalse(analyze(p)['eligible'])
    def test_conflicting_revision_disqualifies_both_files(self):
        a=analyze(recording());b=copy.deepcopy(a);b['sha256']='b'
        self.assertEqual(report([a,b])['accepted_recordings'],0)
    def test_only_updates_app_created_report_file(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);cloud=root/'cloud';cloud.mkdir();cache=root/'state'/'cache.json'
            self.assertTrue(cycle(cloud,cache)['waiting_for_phone_report_file'])
            target=cloud/REPORT_NAME;self.assertFalse(target.exists())
            target.write_text('');r=cycle(cloud,cache)
            self.assertFalse(r['waiting_for_phone_report_file']);before=target.read_bytes()
            cycle(cloud,cache);self.assertEqual(target.read_bytes(),before)

if __name__=='__main__': unittest.main()
