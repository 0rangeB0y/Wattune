"""Offline, independently decodable BLE-frame size comparison; never opens an adapter."""
import argparse,collections,hashlib,json,struct,sys,zlib,time
from pathlib import Path
from protocol import Packet,SAMPLE
from measurements import BY_KEY
from ordered_codec import encode_ordered,decode_ordered

def corpus(path):
    packets=[];skips=collections.Counter()
    for line in Path(path).read_text(encoding='utf-8-sig').splitlines():
        row=json.loads(line)
        if 'packet_hex' in row:
            p=Packet.decode(bytes.fromhex(row['packet_hex']))
            if p.kind==SAMPLE:packets.append(p)
        elif 'channel' in row:
            definition=BY_KEY.get(row['channel'])
            if not definition:skips['unknown_channel']+=1;continue
            raw=bytes.fromhex(row.get('raw_hex',''))
            if len(raw)!=definition['width']:skips['missing_or_noncanonical_raw_bytes']+=1;continue
            p=Packet(SAMPLE,0,1,len(packets)+1,round(row['elapsed_mono_s']*1000),definition['id'],raw,version=2)
            try:p.encode()
            except ValueError:skips['noncanonical_packet']+=1;continue
            packets.append(p)
    return packets,dict(skips)

def chunks(packets,limit,window_ms):
    at=0
    while at<len(packets):
        first=packets[at];end=at+1
        while end<len(packets) and end-at<limit:
            p=packets[end];prev=packets[end-1]
            if p.sequence!=prev.sequence+1 or p.stream!=first.stream or p.flags!=first.flags or not prev.tick_ms<=p.tick_ms<=first.tick_ms+min(window_ms,65535):break
            end+=1
        yield packets[at:end];at=end

def old_frame(group):
    if len(group)==1:return group[0].encode() # Existing firmware's individual-packet fallback.
    first=group[0];out=bytearray(struct.pack('<BBBBIII',0x57,3,first.flags,len(group),first.stream,first.sequence,first.tick_ms))
    for p in group:out.extend(bytes([p.pid])+struct.pack('<H',p.tick_ms-first.tick_ms)+p.raw)
    return bytes(out)

def compare(packets,limit,window_ms):
    import lz4.block,zstandard,heatshrink2
    zstd=zstandard.ZstdCompressor(level=3)
    def deflate(b):
        c=zlib.compressobj(6,zlib.DEFLATED,-15);return c.compress(b)+c.flush()
    codecs={'raw_deflate':(deflate,lambda b,n:zlib.decompress(b,-15)),
            'lz4':(lambda b:lz4.block.compress(b,store_size=False),lambda b,n:lz4.block.decompress(b,uncompressed_size=n)),
            'zstandard':(zstd.compress,lambda b,n:zstandard.ZstdDecompressor().decompress(b,max_output_size=n)),
            'heatshrink':(lambda b:heatshrink2.compress(b,window_sz2=8,lookahead_sz2=4),lambda b,n:heatshrink2.decompress(b,window_sz2=8,lookahead_sz2=4))}
    old=[];ordered=[];modes=collections.Counter();batch_sizes=collections.Counter();start=time.perf_counter()
    for group in chunks(packets,limit,window_ms):
        old.append(old_frame(group));at=0
        while at<len(group):
            encoded,count=encode_ordered(group[at:])
            assert count and decode_ordered(encoded)==group[at:at+count]
            ordered.append(encoded);modes[str((encoded[16]>>5)&3)]+=1;batch_sizes[str(count)]+=1;at+=count
    result={'readings':len(packets),'legacy_bytes':len(packets)*20,'v3_bytes':sum(map(len,old)),
            'ordered_bytes':sum(map(len,ordered)),'v3_notifications':len(old),'ordered_notifications':len(ordered),
            'ordered_modes':dict(modes),'ordered_batch_sizes':dict(batch_sizes),'external_codecs':{}}
    for name,(compress,decompress) in codecs.items():
        entry={}
        for label,frames in [('v3',old),('ordered',ordered)]:
            total=0;compressed_frames=0;begin=time.perf_counter()
            for frame in frames:
                compressed=compress(frame);assert decompress(compressed,len(frame))==frame
                if len(compressed)+4<len(frame):total+=len(compressed)+4;compressed_frames+=1
                else:total+=len(frame)
            entry[label]={'bytes':total,'compressed_frames':compressed_frames,'host_seconds':round(time.perf_counter()-begin,4)}
        result['external_codecs'][name]=entry
    result['reduction_vs_legacy_pct']=round(100*(1-result['ordered_bytes']/result['legacy_bytes']),2)
    result['reduction_vs_v3_pct']=round(100*(1-result['ordered_bytes']/result['v3_bytes']),2)
    result['including_7_byte_ATT_L2CAP_reduction_pct']=round(100*(1-(result['ordered_bytes']+7*len(ordered))/(27*len(packets))),2)
    return result

def main():
    parser=argparse.ArgumentParser();parser.add_argument('inputs',nargs='+');parser.add_argument('--output',required=True);args=parser.parse_args()
    report={'methodology':'Offline replay, exact raw bytes. Desktop elapsed time rounded to milliseconds to model A0 ticks. Skips reported. Existing missing phone packets are not reconstructed. Frames independent, max 16 readings, no cross-frame dictionaries. External codecs reset every frame and include 4-byte codec/length wrapper with raw fallback. Payload counts exclude status, ACK, radio fragmentation, encryption and retransmissions. Host codec time is not ESP32 performance.','files':[]}
    for file in args.inputs:
        packets,skips=corpus(file)
        item={'file':Path(file).name,'sha256':hashlib.sha256(Path(file).read_bytes()).hexdigest(),'readings':len(packets),'channels':len({p.pid for p in packets}),'skipped':skips}
        if not packets:continue
        item['twenty_ms']=compare(packets,16,20);item['sixteen_reading_backlog']=compare(packets,16,65535)
        report['files'].append(item)
        print(json.dumps({k:v for k,v in item.items() if k not in ('twenty_ms','sixteen_reading_backlog')}))
        print(json.dumps({'twenty_ms':item['twenty_ms'],'sixteen_reading_backlog':item['sixteen_reading_backlog']}))
    Path(args.output).write_text(json.dumps(report,indent=2)+'\n')
if __name__=='__main__':main()
