#pragma once
#include "collector.h"
#include "bench_ecu.h"
#include "wire.h"
namespace Wattune {
struct CollectorFixture {
    BenchECU bench;
    Gateway gateway;
    Collector collector;
    uint32_t now=0; unsigned samples=0; bool seen[63]{};
    CollectorFixture():gateway(host,can,legacy,this),collector(gateway,out,this) {
        gateway.response=response;gateway.responseContext=this;collector.reset();collector.enabled=true;
    }
    static bool host(void*,const Frame&) {return true;}
    static bool can(void* p,const Frame& f) {auto& t=*static_cast<CollectorFixture*>(p);t.bench.input(f,t.now);return true;}
    static void legacy(void*,uint8_t,uint16_t,uint32_t) {}
    static void out(void* p,uint8_t id,const uint8_t*,size_t,uint32_t) {auto& t=*static_cast<CollectorFixture*>(p);t.seen[id]=true;++t.samples;}
    static void response(void* p,const uint8_t* req,size_t rn,const uint8_t* data,size_t n,bool phone,uint32_t now) {
        static_cast<CollectorFixture*>(p)->collector.receive(req,rn,data,n,phone,now);
    }
    void run(unsigned ticks=6000) {
        for(unsigned i=0;i<ticks;i++) {
            ++now;bench.poll(now);Frame f;
            while(bench.pop(f))gateway.can(f,now);
            gateway.poll(now,false);collector.poll(now);
        }
    }
};
inline int runCollectorTests(unsigned& checks) {
    #define CHECK_WIDE(expr) do { ++checks; if(!(expr)) { delete t; return __LINE__; } } while(0)
    auto* t=new CollectorFixture();
    t->run();CHECK_WIDE(t->collector.identity==2);
    for(unsigned i=1;i<=62;i++)CHECK_WIDE(t->seen[i]);
    CHECK_WIDE(t->collector.failures==0 && t->gateway.timeouts==0);
    const unsigned before=t->samples;
    uint8_t req[]={0x22,0x20,0x29,0x20,0x2a},bad[]={0x62,0x20,0x29,1,2,0xff,0xff,3,4};
    CHECK_WIDE(!t->collector.decode(req,5,bad,9,t->now));CHECK_WIDE(t->samples==before);
    uint8_t mreq[]={6,0xa2},mdata[]={0x46,0xa2,0x0b,0x24,0,1,0,0,0xff,0xff,0xa2,0x0c,0x25,0,1,0,0,0xff,0xff};
    CHECK_WIDE(!t->collector.decode(mreq,2,mdata,19,t->now));CHECK_WIDE(t->samples==before);
    t->collector.backpressure=true;const auto requests=t->gateway.completed;t->run(100);
    CHECK_WIDE(t->gateway.completed<=requests+1); // finish in-flight read, start no new ones
    delete t;t=new CollectorFixture();t->bench.badIdentity=true;t->run();
    CHECK_WIDE(t->collector.identity==3 && t->bench.measurementRequests==0);
    for(unsigned i=23;i<=62;i++)CHECK_WIDE(!t->seen[i]);
    CHECK_WIDE(t->seen[1] && t->seen[2]);
    delete t;t=new CollectorFixture();t->bench.maxDIDs=1;t->run(12000);
    CHECK_WIDE(t->collector.identity==2);
    for(unsigned i=1;i<=62;i++)CHECK_WIDE(t->seen[i]); // rejected groups split down to individual reads
    Ring<16> buffer;uint8_t raw[]={0x12,0x34};
    for(unsigned i=1;i<=20;i++)buffer.push(packetV2(1,1,123,i,i,raw,2));
    CHECK_WIDE(buffer.size()==16 && buffer.dropped==4);
    CHECK_WIDE(!buffer.acknowledgeThrough(999,8));CHECK_WIDE(buffer.acknowledgeThrough(123,8));
    CHECK_WIDE(buffer.size()==12 && get32(buffer.front()->bytes+8)==9);
    CHECK_WIDE(!buffer.acknowledgeThrough(123,8));CHECK_WIDE(!buffer.acknowledgeThrough(123,99));
    CHECK_WIDE(buffer.front()->bytes[1]==2 && buffer.front()->bytes[16]==0x12);
    delete t;
    #undef CHECK_WIDE
    return 0;
}
}
