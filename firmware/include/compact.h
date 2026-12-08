#pragma once
#include "wire.h"
#include "measurements.h"
namespace Wattune {
// BLE envelope only. Journals retain the original, exact 20-byte v2 packets.
// Header: magic, envelope version 3, source flags, count, stream, first seq, base tick.
// Records: channel, uint16 LE milliseconds from base tick, original raw value bytes.
constexpr size_t compactLimit=16, compactBytes=182; // shared buffer; v3 itself is at most 128 bytes
struct CompactFrame { uint8_t bytes[compactBytes]{}; size_t size=0,count=0; uint32_t lastSequence=0; };
template<size_t Capacity>
CompactFrame compactNotification(const Ring<Capacity>& samples,uint32_t sent,size_t maxBytes) {
    CompactFrame result;
    if(maxBytes>compactBytes)maxBytes=compactBytes;
    const Packet* first=nextNotification(samples,sent);
    if(!first || maxBytes<20)return result;
    const uint32_t base=get32(first->bytes+12), firstSeq=get32(first->bytes+8);
    uint32_t previousTick=base;
    memcpy(result.bytes,first->bytes,16);result.bytes[1]=3;result.bytes[2]=first->bytes[3];result.bytes[3]=0;
    size_t offset=16;
    for(size_t i=0;i<notificationWindow && i<samples.size() && result.count<compactLimit;i++) {
        const auto& p=*samples.at(i);const uint32_t seq=get32(p.bytes+8);
        if(seq<=sent)continue;
        const uint8_t channel=p.bytes[2];const uint32_t tick=get32(p.bytes+12);
        if(p.bytes[0]!=0x57 || p.bytes[1]!=2 || !channel || channel>measurementCount || p.bytes[3]&~1u ||
           p.bytes[3]!=first->bytes[3] || get32(p.bytes+4)!=get32(first->bytes+4) ||
           uint64_t(seq)!=uint64_t(firstSeq)+result.count || tick<previousTick || tick-base>65535)break;
        const auto& m=measurements[channel-1];
        if(m.id!=channel || offset+3+m.width>maxBytes)break;
        result.bytes[offset++]=channel;
        result.bytes[offset++]=uint8_t(tick-base);result.bytes[offset++]=uint8_t((tick-base)>>8);
        memcpy(result.bytes+offset,p.bytes+16,m.width);offset+=m.width;
        ++result.count;result.lastSequence=seq;previousTick=tick;
    }
    result.bytes[3]=uint8_t(result.count);result.size=result.count?offset:0;
    return result;
}
}
