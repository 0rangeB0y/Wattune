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
    def test_complete_packets_can_hide_sampling_holes(self):
        p=recording(seconds=20)
        p['events']=[e for e in p['events'] if e['channel']!='speed' or not 5<=e['elapsed_mono_s']<=7]
        p.update(reduced_sampling=True,peak_queued=1540)
        a=analyze(p)
        self.assertEqual(a['missing'],0)
        self.assertEqual(a['sampling']['speed_gaps'],1)
        self.assertEqual(a['sampling']['longest_speed_gap_s'],4)
        self.assertEqual(a['seconds']['warm_operation'],16)
        self.assertEqual(a['seconds']['warm_cruise'],3)
        self.assertTrue(any('reduced sampling' in n for n in report([a])['review_notes']))

    def test_possible_gap_keeps_separate_drives_and_skips_parked_starts(self):
        a=analyze(recording(10))
        b=copy.deepcopy(a)
        b.update(session_id='second',sha256='b',stream=2,start='2026-12-08T12:03:05.783+00:00',
                 end='2026-12-08T12:03:15.783+00:00',drive_id='another')
        b['sampling']['first']['utc']=b['start']
        r=report([b,a,a])
        self.assertEqual(r['possible_gaps'][0]['seconds'],175.783)
        self.assertFalse(r['possible_gaps'][0]['same_drive_id'])
        self.assertEqual(r['accepted_recordings'],2)
        self.assertEqual(r['items'][-1]['achieved_minutes'],.33)
        b['sampling']['first']['kmh']=0
        self.assertFalse(report([a,b])['possible_gaps'])
        a['drive_id']=b['drive_id']
        self.assertTrue(report([a,b])['possible_gaps'])
        b['eligible']=False
        self.assertFalse(report([a,b])['possible_gaps'])

    def test_cycle_results_are_not_summed_and_cold_trims_do_not_count(self):
        p=recording(3,speed=lambda t:0)
        for t,v in enumerate([4,14,0,1]):
            for channel,value in [('vw_pedal',0),('long_trim',7.81),('m6_misfires_1',v),('vw_low_fuel_actual',6.666)]:
                p['events'].append({'channel':channel,'value':value,'elapsed_mono_s':t,
                                    'timestamp_utc':f'2026-12-08T12:00:0{t}+00:00'})
        p['events'].sort(key=lambda e:e['elapsed_mono_s'])
        data=analyze(p)['diagnostics']
        self.assertEqual(data['trims']['idle_long_trim']['n'],4)
        self.assertTrue(data['low_side_fixed'])
        self.assertEqual(data['cycle_monitors'][0]['last'],1)
        self.assertEqual(data['cycle_monitors'][0]['largest_rise']['change'],10)
        self.assertTrue(data['cycle_monitors'][0]['decreased'])
        self.assertIsNone(data['cycle_monitors'][1])
        for event in p['events']:
            if event['channel']=='coolant':event['value']=20
        self.assertFalse(analyze(p)['diagnostics']['trims'])

    def test_only_updates_app_created_report_file(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);cloud=root/'cloud';cloud.mkdir();cache=root/'state'/'cache.json'
            self.assertTrue(cycle(cloud,cache)['waiting_for_phone_report_file'])
            target=cloud/REPORT_NAME;self.assertFalse(target.exists())
            target.write_text('');r=cycle(cloud,cache)
            self.assertFalse(r['waiting_for_phone_report_file']);before=target.read_bytes()
            cycle(cloud,cache);self.assertEqual(target.read_bytes(),before)

if __name__=='__main__': unittest.main()
