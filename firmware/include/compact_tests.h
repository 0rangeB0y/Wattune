#pragma once
#include "compact.h"
namespace Wattune {
inline int runCompactTests(unsigned& checks) {
    #define CHECK_PACK(expr) do { ++checks;if(!(expr))return __LINE__; } while(0)
    Ring<128> ring;uint8_t rpm[]={0x0f,0xa0},speed[]={42};
    ring.push(packetV2(1,1,0x12345678,1,100,rpm,2));
    ring.push(packetV2(2,1,0x12345678,2,105,speed,1));
    const uint8_t golden[]={0x57,3,1,2,0x78,0x56,0x34,0x12,1,0,0,0,100,0,0,0,1,0,0,0x0f,0xa0,2,5,0,42};
    auto frame=compactNotification(ring,0,182);
    CHECK_PACK(frame.count==2 && frame.size==sizeof(golden));
    CHECK_PACK(memcmp(frame.bytes,golden,sizeof(golden))==0);
    CHECK_PACK(compactNotification(ring,0,20).count==0); // default MTU: fall back to v2
    CHECK_PACK(compactNotification(ring,0,21).count==1);
    CHECK_PACK(compactNotification(ring,0,24).count==1);
    CHECK_PACK(compactNotification(ring,1,182).lastSequence==2);
    CHECK_PACK(compactNotification(ring,2,182).count==0);
    // Every channel's raw bytes survive packing exactly, including float/signed bits.
    ring.clear();uint32_t seq=0;
    for(const auto& m:measurements) {
        uint8_t raw[]={uint8_t(0x80+m.id),0xff,0x42,0x12};
        ring.push(packetV2(m.id,1,77,++seq,1000+seq*5,raw,m.width));
    }
    uint32_t sent=0;size_t totalBytes=0;
    while(const auto* first=nextNotification(ring,sent)) {
        frame=compactNotification(ring,sent,182);
        CHECK_PACK(frame.count>0 && frame.count<=compactLimit && frame.size<=182);
        size_t at=16;
        for(size_t i=0;i<frame.count;i++) {
            const auto channel=frame.bytes[at++];const auto& m=measurements[channel-1];
            const uint16_t delta=frame.bytes[at]|uint16_t(frame.bytes[at+1])<<8;at+=2;
            auto restored=packetV2(channel,frame.bytes[2],get32(frame.bytes+4),get32(frame.bytes+8)+i,get32(frame.bytes+12)+delta,frame.bytes+at,m.width);
            const auto* original=ring.at(get32(restored.bytes+8)-1);
            CHECK_PACK(original && memcmp(original->bytes,restored.bytes,packetSize)==0);at+=m.width;
        }
        CHECK_PACK(at==frame.size);sent=frame.lastSequence;totalBytes+=frame.size;
    }
    CHECK_PACK(sent==62 && totalBytes<62*packetSize/2);
    ring.clear();ring.push(packetV2(1,1,77,1,0,rpm,2));ring.push(packetV2(1,1,77,3,1,rpm,2));
    CHECK_PACK(compactNotification(ring,0,182).count==1); // sequence gap cannot be concealed
    ring.clear();ring.push(packetV2(1,1,77,1,0,rpm,2));ring.push(packetV2(1,1,77,2,65536,rpm,2));
    CHECK_PACK(compactNotification(ring,0,182).count==1); // delta exceeds exact representation
    ring.clear();ring.push(packetV2(1,1,77,1,0,rpm,2));ring.push(packetV2(1,0,77,2,1,rpm,2));
    CHECK_PACK(compactNotification(ring,0,182).count==1); // never mix simulated and real
    #undef CHECK_PACK
    return 0;
}
}
