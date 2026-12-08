import json
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from drive_sync import scan
from simulate import demo_journal
from protocol import Packet, DEMO

class DriveSyncTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name)
        self.source=self.root/'cloud';self.source.mkdir()
        self.real=self.root/'logs';self.demo=self.root/'demo-imports';self.state={}
    def tearDown(self): self.tmp.cleanup()
    def run_scan(self,**kwargs):return scan(self.source,self.real,self.demo,self.state,now=time.time()+10,**kwargs)
    def test_simulation_separated_and_retry_idempotent(self):
        file=self.source/'saved.wattune';demo_journal(file,count=20)
        original=file.read_bytes()
        self.assertEqual(self.run_scan()['imported'],1)
        self.assertFalse(self.real.exists());self.assertEqual(len(list(self.demo.glob('*.json'))),1)
        self.assertEqual(self.run_scan()['imported'],0)
        self.state.clear();self.assertEqual(self.run_scan()['imported'],0)
        self.assertEqual(file.read_bytes(),original)
    def test_real_file_goes_only_to_real_logs(self):
        file=self.source/'real.wattune';demo_journal(file,count=20)
        rows=[json.loads(s) for s in file.read_text().splitlines()]
        for row in rows:
            if 'packet_hex' in row:
                p=Packet.decode(bytes.fromhex(row['packet_hex']));row['packet_hex']=Packet(**(p.__dict__|{'flags':p.flags & ~DEMO})).encode().hex()
        file.write_text(''.join(json.dumps(r)+'\n' for r in rows))
        self.assertEqual(self.run_scan()['imported'],1)
        self.assertTrue(self.real.exists());self.assertFalse(self.demo.exists())
    def test_partial_file_preserved_and_retried_after_change(self):
        file=self.source/'partial.wattune';demo_journal(file,count=20);complete=file.read_bytes()
        file.write_bytes(complete[:-3]);self.assertEqual(len(self.run_scan()['errors']),1)
        self.assertFalse(self.demo.exists());self.assertEqual(file.read_bytes(),complete[:-3])
        file.write_bytes(complete);self.assertEqual(self.run_scan()['imported'],1)
    def test_active_and_recent_files_skipped(self):
        demo_journal(self.source/'Active.wattune',count=20)
        demo_journal(self.source/'new.wattune',count=20)
        self.assertEqual(self.run_scan(settle=60)['checked'],0)
    def test_snapshot_change_not_published(self):
        file=self.source/'saved.wattune';demo_journal(file,count=20)
        import shutil
        original=shutil.copyfile
        def changing(src,dest):
            result=original(src,dest)
            with Path(src).open('ab') as f:f.write(b'\n')
            return result
        with patch('drive_sync.shutil.copyfile',side_effect=changing):self.assertEqual(self.run_scan()['checked'],0)
        self.assertFalse(self.demo.exists())
    def test_source_cannot_be_destination(self):
        with self.assertRaises(ValueError):scan(self.source,self.source,self.demo,{})

if __name__=='__main__':unittest.main()
