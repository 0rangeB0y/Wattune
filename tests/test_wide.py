import json, math, struct, sys, tempfile, unittest, uuid
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from measurements import CATALOG, BY_KEY, decode_measurement
from protocol import Packet,SAMPLE,STATUS,DEMO,ACTIVE,control
from import_recording import read_journal,import_journal

def journal(path,count=124,rate=200):
    def row(packet):return {'type':'packet','received_utc':'2026-12-08T01:00:00+00:00','packet_hex':packet.encode().hex()}
    with Path(path).open('w',encoding='utf-8') as f:
        def write(value):f.write(json.dumps(value)+'\n')
        write({'type':'session','schema':1,'id':str(uuid.uuid4()),'created_utc':'2026-12-08T01:00:00+00:00','vehicle_profile':'jetta-gli','label':'All-channel stress test'})
        write(row(Packet(STATUS,DEMO|ACTIVE,123,0,0,version=2)))
        for i in range(1,count+1):
            channel=(i-1)%62+1;c=CATALOG[channel]
            raw=struct.pack('>f',250.5) if c['format']=='float' else (80 if c['width']==1 else 3200).to_bytes(c['width'],'big')
            write(row(Packet(SAMPLE,DEMO,123,i,i*1000//rate,channel,raw,version=2)))
        write(row(Packet(STATUS,DEMO,123,count,count*1000//rate,version=2)))
        write({'type':'end','reason':'stopped'})

class WideTests(unittest.TestCase):
    def test_all_62_channels_at_minimum_ble_payload(self):
        for channel,c in CATALOG.items():
            raw=struct.pack('>f',250.5) if c['format']=='float' else bytes(c['width'])
            p=Packet(SAMPLE,DEMO,123,1,20,channel,raw,version=2)
            self.assertEqual(len(p.encode()),20);self.assertEqual(Packet.decode(p.encode()),p)
            self.assertTrue(math.isfinite(p.reading()[2]))
    def test_v2_golden_rpm(self):
        p=Packet(SAMPLE,DEMO,0x12345678,1,100,1,bytes.fromhex('0fa0'),version=2)
        self.assertEqual(p.encode().hex(),'570201017856341201000000640000000fa00000')
        self.assertEqual(p.reading(),('rpm','rpm',1000))
    def test_signed_and_scaled_values(self):
        self.assertAlmostEqual(decode_measurement(BY_KEY['vw_knock_1']['id'],bytes.fromhex('ff9c'))[2],-1)
        self.assertAlmostEqual(decode_measurement(BY_KEY['vw_lambda_actual']['id'],bytes.fromhex('0400'))[2],1)
        self.assertAlmostEqual(decode_measurement(BY_KEY['air_charge']['id'],struct.pack('>f',250.5))[2],250.5)
    def test_malformed_v2(self):
        good=bytearray(Packet(SAMPLE,DEMO,123,1,100,1,b'\x0f\xa0',version=2).encode())
        for offset,value in ((2,63),(3,3),(18,1),(19,1)):
            b=good.copy();b[offset]=value
            with self.assertRaises(ValueError):Packet.decode(b)
        with self.assertRaises(ValueError):Packet(SAMPLE,0,123,1,0,62,struct.pack('>f',float('nan')),version=2).encode()
        with self.assertRaises(ValueError):Packet(STATUS,0,123,0,0,version=2,health=b'\x05\0\0\0').encode()
    def test_stress_control_bounds(self):
        self.assertEqual(control(6,123,200,version=2).hex(),'02067b000000c8000000')
        for rate in (0,100,401,0xffffffff):
            with self.assertRaises(ValueError):control(6,123,rate,version=2)
    def test_wide_import_preserves_every_channel_and_warning(self):
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'wide.wattune';journal(path)
            parsed=read_journal(path)
            self.assertEqual(len({e['channel'] for e in parsed['events']}),62)
            self.assertEqual(parsed['missing'],0);self.assertTrue(parsed['complete'])
            low=next(e for e in parsed['events'] if e['channel']=='vw_low_fuel_actual')
            self.assertEqual(low['validation']['status'],'unverified')
            self.assertTrue(any(e['source']=='OBD 06 over BLE' for e in parsed['events']))
            meta=import_journal(path,Path(d)/'demo-imports',allow_demo=True)
            self.assertEqual(len(meta['units']),62);self.assertFalse(meta['context']['ecu_software_matched'])
    def test_mixed_wire_versions_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'wide.wattune';journal(path)
            rows=[json.loads(s) for s in path.read_text().splitlines()]
            rows[2]['packet_hex']=Packet(SAMPLE,DEMO,123,1,5,12,b'\x0f\xa0').encode().hex()
            path.write_text(''.join(json.dumps(r)+'\n' for r in rows))
            with self.assertRaises(ValueError):read_journal(path)

if __name__=='__main__':unittest.main()
