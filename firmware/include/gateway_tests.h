#pragma once
#include "gateway.h"

namespace Wattune {
// Runs on the ESP32 in the CAN-disabled bench image, before BLE starts.
struct TestCapture {
    Frame frames[64]{}; size_t count=0; uint8_t received[128]{}; size_t size=0;
    static bool send(void* p,const Frame& f) { auto& c=*static_cast<TestCapture*>(p); if(c.count==64)return false; c.frames[c.count++]=f; return true; }
    static void receive(void* p,const uint8_t* b,size_t n) { auto& c=*static_cast<TestCapture*>(p); memcpy(c.received,b,n); c.size=n; }
};
struct GatewayCapture {
    TestCapture host,can; unsigned samples=0; uint16_t value=0;
    static bool sendHost(void* p,const Frame& f) { return TestCapture::send(&static_cast<GatewayCapture*>(p)->host,f); }
    static bool sendCan(void* p,const Frame& f) { return TestCapture::send(&static_cast<GatewayCapture*>(p)->can,f); }
    static void sample(void* p,uint8_t,uint16_t v,uint32_t) { auto& c=*static_cast<GatewayCapture*>(p); ++c.samples; c.value=v; }
};
inline int runGatewayTests(unsigned& checks) {
    checks=0;
    #define CHECK(expr) do { ++checks; if(!(expr))return __LINE__; } while(0)
    const uint8_t rpm[]={1,12}, speed[]={1,13}, write[]={0x2e,0x20,0x2f,0,0};
    CHECK(allowedRead(rpm,2)); CHECK(!allowedRead(write,5));
    for(unsigned service=0;service<256;service++) {
        uint8_t p[]={uint8_t(service),0x20,0x2f};
        CHECK(allowedRead(p,3)==(service==0x22));
    }
    const uint8_t badDID[]={0x22,0xff,0xff}, duplicate[]={0x22,0x20,0x2f,0x20,0x2f};
    CHECK(!allowedRead(badDID,3)); CHECK(!allowedRead(duplicate,5));
    Frame parsed;
    CHECK(parseUSB("t7E0802010C0000000000",21,parsed)); CHECK(parsed.b[2]==12);
    CHECK(!parseUSB("t7DF802010C0000000000",21,parsed));
    CHECK(!parseUSB("t7E0802010C000000000Z",21,parsed));
    CHECK(!parseUSB("t7E0802010C0000000000",20,parsed));
    TestCapture c; IsoTP iso(TestCapture::send,TestCapture::receive,&c);
    Frame sf{{4,0x41,12,0x0c,0x80}};
    iso.input(sf,0); CHECK(c.size==4 && c.received[3]==0x80);
    Frame ff{{0x10,10,0x62,0x20,0x2f,1,2,3}}, cf{{0x21,4,5,6,7}};
    iso.input(ff,1); CHECK(iso.rxSize==10 && c.frames[0].b[0]==0x30);
    iso.input(cf,2); CHECK(c.size==10 && c.received[9]==7 && !iso.busy());
    iso.input(ff,3); cf.b[0]=0x22; iso.input(cf,4); CHECK(iso.fault && !iso.busy());
    iso.reset(); iso.input(ff,5); iso.poll(505); CHECK(iso.fault && !iso.busy());
    iso.reset(); ff.b[1]=129; iso.input(ff,6); CHECK(iso.fault && !iso.busy());
    iso.reset(); uint8_t longRequest[24]{}; longRequest[0]=0x22;
    CHECK(iso.start(longRequest,24,10)); size_t count=c.count;
    iso.poll(11); CHECK(c.count==count); // no CF before ECU flow control
    Frame fc{{0x30,1,5}}; iso.input(fc,11); iso.poll(15); CHECK(c.count==count);
    iso.poll(16); CHECK(c.count==count+1 && iso.waiting);
    iso.poll(30); CHECK(c.count==count+1); // block size respected
    iso.input(fc,31); iso.poll(36); CHECK(c.count==count+2 && iso.waiting);
    iso.input(fc,37); iso.poll(42); CHECK(!iso.busy() && c.count==count+3);
    CHECK(iso.start(longRequest,24,50)); fc.b[2]=0x80; iso.input(fc,51); CHECK(iso.fault);
    iso.reset(); CHECK(iso.start(longRequest,24,60)); Frame overflow{{0x32}}; iso.input(overflow,61); CHECK(iso.fault);
    iso.reset(); CHECK(iso.start(longRequest,24,70)); Frame wait{{0x31}};
    for(int i=0;i<4;i++)iso.input(wait,71+i); CHECK(iso.fault);
    iso.reset(); ff.b[1]=10; iso.input(ff,0xfffffff0); iso.poll(484); CHECK(iso.fault); // clock wrap

    GatewayCapture capture; Gateway g(GatewayCapture::sendHost,GatewayCapture::sendCan,GatewayCapture::sample,&capture);
    g.poll(100,true); CHECK(g.owner==Gateway::Phone && capture.can.count==1);
    Frame usbSpeed{{2,1,13}}; g.usb(usbSpeed,101); g.poll(101,true);
    CHECK(g.pendingSize==2 && capture.can.count==1); // no overlapping ECU request
    Frame wrong{{3,0x41,13,25}}; g.can(wrong,102); CHECK(g.owner==Gateway::Phone);
    g.can(sf,103); CHECK(capture.samples==1 && capture.value==3200 && g.owner==Gateway::None);
    g.poll(104,true); CHECK(g.owner==Gateway::USB && capture.can.count==2);
    g.can(wrong,105); CHECK(capture.samples==2 && capture.host.count==1);
    Frame forbidden{{3,0x27,1,0}}; auto before=capture.can.count;
    g.usb(forbidden,106); g.poll(106,false); CHECK(capture.can.count==before && g.rejected==1);
    // Reassemble a long USB request locally, then reject it without CAN output.
    Frame badFF{{0x10,9,0x22,0x20,0x2f,0x20,0x29,0xff}}, badCF{{0x21,0xff,0x20,0x2a}};
    g.usb(badFF,107); g.usb(badCF,108); g.poll(108,false);
    CHECK(capture.can.count==before && g.rejected==2);
    g.poll(200,true); CHECK(g.owner==Gateway::Phone);
    g.usb(usbSpeed,201); g.poll(400,true); CHECK(g.owner==Gateway::None && g.cooling);
    g.can(sf,401); CHECK(capture.samples==2); // discard late timed-out reply
    g.poll(649,true); CHECK(g.owner==Gateway::None);
    g.poll(650,true); CHECK(g.owner==Gateway::USB); // queued USB survives bounded timeout
    g.can(wrong,651); CHECK(g.owner==Gateway::None);
    g.usb(usbSpeed,652); g.poll(652,false);
    Frame pending{{3,0x7f,1,0x78}}; g.can(pending,653); CHECK(g.owner==Gateway::USB);
    g.poll(1552,false); CHECK(g.timeouts==2); // response pending cannot hold bus forever
    #undef CHECK
    return 0;
}
}
