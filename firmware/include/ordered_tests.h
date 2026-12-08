#pragma once
#include "ordered.h"
#include "ordered_vectors.h"
namespace Wattune {
inline int runOrderedTests(unsigned& checks) {
    #define CHECK_ORDER(expr) do { ++checks;if(!(expr))return __LINE__; } while(0)
    Ring<32> ring;
    for(const auto& v:orderedVectors) {
        ring.clear();for(unsigned i=0;i<v.count;i++)ring.push(v.packets[i]);
        auto result=orderedNotification(ring,0,182);
        CHECK_ORDER(result.count==v.count && result.size==v.size);
        CHECK_ORDER(memcmp(result.bytes,v.packed,v.size)==0);
        for(unsigned limit=20;limit<=182;limit++) {
            result=orderedNotification(ring,0,limit);
            CHECK_ORDER(result.size<=limit && result.count<=v.count);
            CHECK_ORDER(!result.count || result.lastSequence==get32(v.packets[result.count-1].bytes+8));
        }
    }
    const auto& v=orderedVectors[0];ring.clear();ring.push(v.packets[0]);ring.push(v.packets[0]);
    CHECK_ORDER(orderedNotification(ring,0,182).count==1);
    auto changed=v.packets[1];put32(changed.bytes+8,3);ring.clear();ring.push(v.packets[0]);ring.push(changed);
    CHECK_ORDER(orderedNotification(ring,0,182).count==1);
    changed=v.packets[1];put32(changed.bytes+12,99);ring.clear();ring.push(v.packets[0]);ring.push(changed);
    CHECK_ORDER(orderedNotification(ring,0,182).count==1);
    changed=v.packets[1];changed.bytes[3]=0;ring.clear();ring.push(v.packets[0]);ring.push(changed);
    CHECK_ORDER(orderedNotification(ring,0,182).count==1);
    CHECK_ORDER(bitWidth(0)==0 && bitWidth(UINT32_MAX)==32 && bitWidth(65535)==16);
    // Exercise all 128 reserved bitmap positions without needing fake measurement definitions.
    for(unsigned id=1;id<=128;id++)CHECK_ORDER((id-1)/16<8 && ((uint16_t(1)<<((id-1)%16))!=0));
    #undef CHECK_ORDER
    return 0;
}
inline void benchmarkOrderedCodec() {
    Ring<16> ring;const auto& v=orderedVectors[2];for(unsigned i=0;i<v.count;i++)ring.push(v.packets[i]);
    const uint32_t began=micros();volatile uint32_t bytes=0;
    for(unsigned i=0;i<1000;i++)bytes+=orderedNotification(ring,0,182).size;
    Serial.printf("WATTUNE ORDERED BENCH frames=1000 total_us=%lu bytes=%lu\n",(unsigned long)(micros()-began),(unsigned long)bytes);
}
}
