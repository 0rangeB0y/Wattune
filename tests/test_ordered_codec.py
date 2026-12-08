import json,random,struct,sys,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from protocol import Packet,SAMPLE
from measurements import CATALOG
from ordered_codec import encode_ordered,decode_ordered,encode_prefix

def sample(channel,seq,tick,raw=None):
    width=CATALOG[channel]['width']
    if raw is None:raw=struct.pack('>f',250.0) if channel==62 else (80 if width==1 else 3200).to_bytes(width,'big')
    return Packet(SAMPLE,1,0x12345678,seq,tick,channel,raw,version=2)

def vectors():
    result=[]
    for label,channels in [('rpm_speed',[1,2]),('permutation',[31,2,16,1,62]),('wide',list(range(23,39))),('wrap',list(range(55,63))+list(range(1,9))),('zero',list(range(1,17))),('maximum',[1,2,16,19,62])]:
        ps=[]
        for i,c in enumerate(channels):
            width=CATALOG[c]['width'];raw=None
            if label=='zero':raw=bytes(width)
            if label=='maximum':raw=bytes.fromhex('7f7fffff') if c==62 else b'\xff'*width
            ps.append(sample(c,i+1,100+i*5,raw))
        data,count=encode_ordered(ps);assert count==len(ps)
        result.append({'name':label,'packed_hex':data.hex(),'packets':[p.encode().hex() for p in ps]})
    ps=[sample(c,i+1,100 if i<4 else 65635) for i,c in enumerate([1,2,16,31,62])]
    data,n=encode_ordered(ps);result.append({'name':'wide_time_delta','packed_hex':data.hex(),'packets':[p.encode().hex() for p in ps]})
    return result

class OrderedTests(unittest.TestCase):
    def test_vectors_and_all_modes_roundtrip(self):
        for vector in vectors():
            ps=[Packet.decode(bytes.fromhex(p)) for p in vector['packets']]
            for mode in range(3):self.assertEqual(decode_ordered(encode_prefix(ps,mode)),ps)
            self.assertEqual(decode_ordered(bytes.fromhex(vector['packed_hex'])),ps)
    def test_deterministic_random_roundtrips(self):
        r=random.Random(91272)
        for _ in range(1000):
            channels=r.sample(list(CATALOG),r.randint(1,16));ps=[];tick=r.randint(0,100000)
            for i,c in enumerate(channels):
                width=CATALOG[c]['width'];raw=struct.pack('>f',r.uniform(-1000,1000)) if c==62 else r.getrandbits(width*8).to_bytes(width,'big')
                tick+=r.randint(0,70);ps.append(sample(c,100+i,tick,raw))
            encoded,n=encode_ordered(ps);self.assertEqual(n,len(ps));self.assertEqual(decode_ordered(encoded),ps)
            self.assertLessEqual(len(encoded),len(encode_prefix(ps,0)))
    def test_mtu_fit_and_independent_frames(self):
        ps=[sample(c,i+1,100+i*5) for i,c in enumerate(range(1,17))]
        for limit in range(20,183):
            data,n=encode_ordered(ps,limit)
            self.assertLessEqual(len(data),limit)
            if n:self.assertEqual(decode_ordered(data),ps[:n])
        # Later frame needs no baseline from a lost earlier frame.
        data,n=encode_ordered(ps[8:]);self.assertEqual(decode_ordered(data),ps[8:])
    def test_duplicates_gaps_and_time_boundaries_split(self):
        for tail in [sample(1,2,101),sample(2,3,101),sample(2,2,99),sample(2,2,65636)]:
            _,n=encode_ordered([sample(1,1,100),tail]);self.assertEqual(n,1)
    def test_reject_truncation_trailing_reserved_fields(self):
        for v in vectors():
            good=bytes.fromhex(v['packed_hex'])
            for end in range(len(good)):
                with self.assertRaises(ValueError):decode_ordered(good[:end])
            with self.assertRaises(ValueError):decode_ordered(good+b'\0')
            for offset,value in [(0,0),(1,3),(2,2),(3,0),(3,17),(16,31),(16,96),(17,0)]:
                bad=bytearray(good);bad[offset]=value
                with self.assertRaises(ValueError):decode_ordered(bad)
    def test_reject_unknown_future_slot_and_sequence_overflow(self):
        good=bytearray(encode_ordered([sample(1,0xffffffff,0)])[0])
        good[17]=128;good[18]=0;good[19]=128 # slot 128 has no definition yet
        with self.assertRaises(ValueError):decode_ordered(good)
        good=bytearray(encode_ordered([sample(1,1,0),sample(2,2,1)])[0]);good[8:12]=b'\xff'*4
        with self.assertRaises(ValueError):decode_ordered(good)
    def test_malformed_input_never_indexes_outside_buffer(self):
        r=random.Random(194)
        for _ in range(3000):
            data=bytes(r.getrandbits(8) for _ in range(r.randrange(200)))
            try:decode_ordered(data)
            except ValueError:pass

if __name__=='__main__':unittest.main()
