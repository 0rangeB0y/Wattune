#pragma once
#include "compact.h"
namespace Wattune {
// Envelope 4: canonical channel-slot order, 128-slot hierarchical presence map,
// exact acquisition permutation, adaptive time bits and lossless integer packing.
// All dictionaries/bases are local to one frame. No heap, no inter-frame state.
constexpr unsigned bitWidth(uint32_t value) { unsigned n=0;while(value){++n;value>>=1;}return n; }
struct BitWriter {
    CompactFrame& frame;size_t at;bool valid=true;
    bool put(uint32_t value,unsigned width) {
        if(width>32 || uint64_t(value)>=(uint64_t(1)<<width) || at+width>compactBytes*8){valid=false;return false;}
        for(unsigned i=width;i>0;--i,++at)frame.bytes[at/8]|=uint8_t((value>>(i-1))&1u)<<(7-at%8);
        return true;
    }
};
inline uint32_t rawInteger(const Packet& p,unsigned width) {
    uint32_t value=0;for(unsigned i=0;i<width;i++)value=(value<<8)|p.bytes[16+i];return value;
}
inline CompactFrame encodeOrderedPrefix(const Packet* const* packets,size_t count,unsigned mode) {
    CompactFrame result;
    if(!count || count>16 || mode>2)return result;
    const auto& first=*packets[0];uint8_t order[16]{};uint16_t masks[8]{};
    uint32_t minima[5]={},maxima[5]={};bool used[5]{};unsigned widths[5]{};
    for(unsigned i=1;i<=4;i++)minima[i]=UINT32_MAX;
    bool permuted=false;
    for(size_t i=0;i<count;i++) {
        order[i]=i;const auto id=packets[i]->bytes[2];const auto* m=measurement(id);
        if(!id || id>128 || !m || !m->width || m->width>4)return result;
        const uint16_t bit=uint16_t(1)<<((id-1)%16);
        if(masks[(id-1)/16]&bit)return result;
        masks[(id-1)/16]|=bit;
        const auto value=rawInteger(*packets[i],m->width);used[m->width]=true;
        if(value<minima[m->width])minima[m->width]=value;
        if(value>maxima[m->width])maxima[m->width]=value;
        size_t j=i;while(j && packets[order[j-1]]->bytes[2]>id){order[j]=order[j-1];--j;}order[j]=i;
    }
    for(size_t i=0;i<count;i++)if(order[i]!=i)permuted=true;
    const uint32_t base=get32(first.bytes+12);
    const unsigned timeBits=bitWidth(get32(packets[count-1]->bytes+12)-base);
    memcpy(result.bytes,first.bytes,16);result.bytes[1]=4;result.bytes[2]=first.bytes[3];result.bytes[3]=count;
    result.bytes[16]=uint8_t(timeBits|(mode<<5)|(permuted?128:0));size_t at=18;
    for(unsigned bank=0;bank<8;bank++)if(masks[bank]) {
        result.bytes[17]|=uint8_t(1)<<bank;
        result.bytes[at++]=uint8_t(masks[bank]);result.bytes[at++]=uint8_t(masks[bank]>>8);
    }
    BitWriter writer{result,at*8};
    for(unsigned native=1;native<=4;native++)if(used[native]) {
        if(mode!=2)minima[native]=0;
        widths[native]=mode?bitWidth(maxima[native]-minima[native]):native*8;
        if(mode)writer.put(widths[native],6);
        if(mode==2)writer.put(minima[native],native*8);
    }
    const unsigned positionBits=bitWidth(count-1);
    for(size_t slot=0;slot<count;slot++) {
        const auto index=order[slot];const auto& p=*packets[index];const auto native=measurement(p.bytes[2])->width;
        if(permuted)writer.put(index,positionBits);
        if(index)writer.put(get32(p.bytes+12)-base,timeBits);
        writer.put(rawInteger(p,native)-minima[native],widths[native]);
    }
    if(!writer.valid)return CompactFrame{};
    result.size=(writer.at+7)/8;result.count=count;result.lastSequence=get32(packets[count-1]->bytes+8);return result;
}
template<size_t Capacity>
CompactFrame orderedNotification(const Ring<Capacity>& samples,uint32_t sent,size_t maxBytes) {
    const Packet* packets[16]{};size_t count=0;uint16_t seen[8]{};
    for(size_t i=0;i<notificationWindow && i<samples.size() && count<16;i++) {
        const auto* p=samples.at(i);const auto seq=get32(p->bytes+8);if(seq<=sent)continue;
        const auto id=p->bytes[2];const auto* m=measurement(id);const auto tick=get32(p->bytes+12);
        if(p->bytes[0]!=0x57 || p->bytes[1]!=2 || p->bytes[3]&~1u || !id || id>128 || !m || m->width<1 || m->width>4 || !seq || !get32(p->bytes+4) || tick>86400000)break;
        if(count && (get32(p->bytes+4)!=get32(packets[0]->bytes+4) || p->bytes[3]!=packets[0]->bytes[3] ||
           uint64_t(seq)!=uint64_t(get32(packets[count-1]->bytes+8))+1 || tick<get32(packets[count-1]->bytes+12) || tick-get32(packets[0]->bytes+12)>65535))break;
        const uint16_t bit=uint16_t(1)<<((id-1)%16);if(seen[(id-1)/16]&bit)break;
        seen[(id-1)/16]|=bit;packets[count++]=p;
    }
    // Longest fitting prefix; ties choose the simplest representation.
    while(count) {
        CompactFrame best;
        for(unsigned mode=0;mode<=2;mode++) {
            const auto candidate=encodeOrderedPrefix(packets,count,mode);
            if(candidate.size && candidate.size<=maxBytes && (!best.size || candidate.size<best.size))best=candidate;
        }
        if(best.size)return best;--count;
    }
    return CompactFrame{};
}
}
