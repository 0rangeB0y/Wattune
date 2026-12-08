#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

namespace Wattune {
// Bounded classic CAN ISO-TP, normal addressing. All callbacks run in loop().
// The same implementation terminates the USB and ECU sides independently:
// no USB frame is forwarded before the complete request has been validated.
struct Frame { uint8_t b[8]{}; };
template<size_t Capacity> struct IsoTPBuffer {
    using Send = bool (*)(void*, const Frame&);
    using Receive = void (*)(void*, const uint8_t*, size_t);
    Send send; Receive receive; void* context;
    uint8_t rx[Capacity]{}, tx[Capacity]{};
    size_t rxSize=0, rxAt=0, txSize=0, txAt=0;
    uint8_t rxSeq=1, txSeq=1, block=0, blockSent=0, waits=0;
    bool waiting=false, fault=false;
    uint32_t rxTime=0, txTime=0, next=0, separation=0;
    IsoTPBuffer(Send s, Receive r, void* c):send(s),receive(r),context(c) {}
    bool busy() const { return txSize || rxSize; }
    void reset() { rxSize=rxAt=txSize=txAt=0; waiting=false; fault=false; }
    bool emit(const Frame& f) {
        if (send(context,f)) return true;
        reset(); fault=true; return false;
    }
    bool start(const uint8_t* p, size_t n, uint32_t now) {
        if (busy() || !n || n>sizeof(tx)) return false;
        fault=false;
        Frame f;
        if (n<=7) { f.b[0]=uint8_t(n); memcpy(f.b+1,p,n); return emit(f); }
        memcpy(tx,p,n); txSize=n; txAt=6; txSeq=1; waits=0;
        waiting=true; txTime=now; f.b[0]=0x10|(n>>8); f.b[1]=n;
        memcpy(f.b+2,p,6); return emit(f);
    }
    void input(const Frame& f, uint32_t now) {
        const auto* b=f.b; const unsigned kind=b[0]>>4;
        if (kind==3) {
            if (!txSize || !waiting) return;
            if (b[0]==0x31 && ++waits<=3) { txTime=now; return; }
            if (b[0]!=0x30 || (b[2]>0x7f && (b[2]<0xf1 || b[2]>0xf9))) { reset(); fault=true; return; }
            // Round sub-millisecond STmin up to 1 ms; never transmit early.
            separation=b[2]<=0x7f ? b[2] : 1;
            block=b[1]; blockSent=0; waiting=false; next=now+separation; txTime=now;
        } else if (kind==0) {
            const size_t n=b[0]&15;
            if (rxSize || txSize || !n || n>7) { reset(); fault=true; return; }
            receive(context,b+1,n);
        } else if (kind==1) {
            const size_t n=((b[0]&15)<<8)|b[1];
            if (busy() || n<8 || n>sizeof(rx)) { reset(); fault=true; return; }
            rxSize=n; rxAt=6; rxSeq=1; rxTime=now; memcpy(rx,b+2,6);
            Frame fc; fc.b[0]=0x30; emit(fc);
        } else if (kind==2) {
            if (!rxSize) return;
            if ((b[0]&15)!=rxSeq) { reset(); fault=true; return; }
            size_t n=rxSize-rxAt; if(n>7)n=7;
            memcpy(rx+rxAt,b+1,n); rxAt+=n; rxSeq=(rxSeq+1)&15; rxTime=now;
            if(rxAt==rxSize) { const size_t total=rxSize; rxSize=0; receive(context,rx,total); }
        }
    }
    void poll(uint32_t now) {
        if ((rxSize && uint32_t(now-rxTime)>=500) || (txSize && uint32_t(now-txTime)>=500)) {
            reset(); fault=true; return;
        }
        if (!txSize || waiting || int32_t(now-next)<0) return;
        Frame f; f.b[0]=0x20|txSeq; size_t n=txSize-txAt; if(n>7)n=7;
        memcpy(f.b+1,tx+txAt,n);
        if(!emit(f))return;
        txAt+=n; txSeq=(txSeq+1)&15; txTime=now; next=now+separation;
        if (txAt==txSize) { txSize=0; waiting=false; }
        else if(block && ++blockSent>=block) waiting=true;
    }
};
using IsoTP = IsoTPBuffer<128>;
}
