"""Independent, lossless ordered BLE envelope v4. No adapter or vehicle access."""
import struct
from protocol import Packet, SAMPLE
from measurements import CATALOG

class Bits:
    def __init__(self, data=b''):
        self.data=bytearray(data); self.at=len(data)*8
    def put(self, value, width):
        if width<0 or width>32 or value<0 or value >= 1<<width: raise ValueError('bit overflow')
        for bit in range(width-1,-1,-1):
            if self.at//8==len(self.data): self.data.append(0)
            self.data[self.at//8] |= ((value>>bit)&1) << (7-self.at%8);self.at+=1

class Reader:
    def __init__(self,data,at):self.data=data;self.at=at*8
    def get(self,width):
        if not 0<=width<=32 or self.at+width>len(self.data)*8:raise ValueError('truncated bits')
        value=0
        for _ in range(width):
            value=value*2+((self.data[self.at//8]>>(7-self.at%8))&1);self.at+=1
        return value
    def finish(self):
        if (self.at+7)//8!=len(self.data):raise ValueError('trailing data')
        while self.at<len(self.data)*8:
            if self.get(1):raise ValueError('nonzero padding')

def _prefix(packets):
    result=[];seen=set()
    for p in packets[:16]:
        if p.kind!=SAMPLE or p.version!=2 or p.pid not in CATALOG:break
        p.encode() # canonical raw width, flags and catalog
        if result:
            first=result[0];last=result[-1]
            if p.stream!=first.stream or p.flags!=first.flags or p.sequence!=last.sequence+1 or p.tick_ms<last.tick_ms or p.tick_ms-first.tick_ms>65535:break
        if p.pid in seen:break
        result.append(p);seen.add(p.pid)
    return result

def encode_prefix(packets, mode):
    if not packets or len(packets)>16 or mode not in (0,1,2):raise ValueError('invalid prefix')
    first=packets[0];order=sorted(range(len(packets)),key=lambda i:packets[i].pid)
    perm=order!=list(range(len(packets)));timebits=(packets[-1].tick_ms-first.tick_ms).bit_length()
    header=struct.pack('<BBBBIII',0x57,4,first.flags,len(packets),first.stream,first.sequence,first.tick_ms)
    masks=[0]*8
    for p in packets:masks[(p.pid-1)//16] |= 1<<((p.pid-1)%16)
    data=bytearray(header);data.append(timebits | mode<<5 | int(perm)<<7)
    data.append(sum(1<<i for i,mask in enumerate(masks) if mask))
    for mask in masks:
        if mask:data.extend(struct.pack('<H',mask))
    bits=Bits(data); widths={};bases={}
    for native in sorted({len(p.raw) for p in packets}):
        values=[int.from_bytes(p.raw,'big') for p in packets if len(p.raw)==native]
        base=min(values) if mode==2 else 0
        width=(max(values)-base).bit_length() if mode else native*8
        widths[native]=width;bases[native]=base
        if mode:bits.put(width,6)
        if mode==2:bits.put(base,native*8)
    positionbits=(len(packets)-1).bit_length()
    for index in order:
        p=packets[index]
        if perm:bits.put(index,positionbits)
        if index:bits.put(p.tick_ms-first.tick_ms,timebits)
        bits.put(int.from_bytes(p.raw,'big')-bases[len(p.raw)],widths[len(p.raw)])
    return bytes(bits.data)

def encode_ordered(packets,max_bytes=182):
    packets=_prefix(packets)
    while packets:
        encoded=min((encode_prefix(packets,m) for m in range(3)),key=len)
        if len(encoded)<=min(max_bytes,182):return encoded,len(packets)
        packets.pop()
    return b'',0

def decode_ordered(data):
    if not 20<=len(data)<=182:raise ValueError('invalid length')
    magic,version,flags,count,stream,seq,tick=struct.unpack('<BBBBIII',data[:16])
    mode=(data[16]>>5)&3;timebits=data[16]&31;perm=bool(data[16]&128)
    if magic!=0x57 or version!=4 or flags&~1 or not 1<=count<=16 or not stream or not seq or seq+count-1>0xffffffff or tick>86400000 or mode==3 or timebits>16:raise ValueError('invalid header')
    channels=[];at=18
    for bank in range(8):
        if not data[17]&(1<<bank):continue
        if at+2>len(data):raise ValueError('truncated presence map')
        mask=int.from_bytes(data[at:at+2],'little');at+=2
        if not mask:raise ValueError('empty bank')
        channels += [bank*16+slot+1 for slot in range(16) if mask&(1<<slot)]
    if len(channels)!=count or any(c not in CATALOG for c in channels):raise ValueError('unknown layout/count')
    reader=Reader(data,at);widths={};bases={}
    for native in sorted({CATALOG[c]['width'] for c in channels}):
        width=reader.get(6) if mode else native*8
        if width>native*8:raise ValueError('invalid value width')
        widths[native]=width;bases[native]=reader.get(native*8) if mode==2 else 0
    result=[None]*count;positionbits=(count-1).bit_length()
    for slot,channel in enumerate(channels):
        position=reader.get(positionbits) if perm else slot
        if position>=count or result[position] is not None:raise ValueError('invalid acquisition order')
        offset=reader.get(timebits) if position else 0
        native=CATALOG[channel]['width'];value=bases[native]+reader.get(widths[native])
        if value>=1<<(native*8) or tick+offset>86400000:raise ValueError('overflow')
        packet=Packet(SAMPLE,flags,stream,seq+position,tick+offset,channel,value.to_bytes(native,'big'),version=2)
        packet.encode();result[position]=packet
    reader.finish()
    if any(a.tick_ms>b.tick_ms for a,b in zip(result,result[1:])):raise ValueError('backward acquisition time')
    return result
