#pragma once
#include "isotp.h"
#include "read_allowlist.h"

namespace Wattune {
struct Gateway {
    using Response=void (*)(void*,const uint8_t*,size_t,const uint8_t*,size_t,bool,uint32_t);
    Response response=nullptr; void* responseContext=nullptr;
    using Sample=void (*)(void*, uint8_t, uint16_t, uint32_t);
    IsoTP host, ecu;
    IsoTP::Send sendHost, sendECU; Sample sample; void* context;
    uint32_t now=0, started=0, cooldownUntil=0, lastPoll=0;
    uint32_t completed=0, timeouts=0, rejected=0;
    uint8_t request[17]{}, pending[17]{};
    size_t requestSize=0, pendingSize=0;
    enum Owner { None, USB, Phone } owner=None;
    uint8_t nextPID=0x0c;
    bool phoneActive=false, cooling=false;
    Gateway(IsoTP::Send h, IsoTP::Send c, Sample s, void* ctx):
        host(hostSend,hostReceive,this),ecu(ecuSend,ecuReceive,this),sendHost(h),sendECU(c),sample(s),context(ctx) {}
    static bool hostSend(void* p,const Frame& f) { auto& g=*static_cast<Gateway*>(p); return g.sendHost(g.context,f); }
    static bool ecuSend(void* p,const Frame& f) { auto& g=*static_cast<Gateway*>(p); return g.sendECU(g.context,f); }
    static void hostReceive(void* p,const uint8_t* data,size_t n) {
        auto& g=*static_cast<Gateway*>(p);
        if(!allowedRead(data,n) || g.pendingSize || g.owner==USB) { ++g.rejected; return; }
        memcpy(g.pending,data,n); g.pendingSize=n;
    }
    static void ecuReceive(void* p,const uint8_t* data,size_t n) {
        auto& g=*static_cast<Gateway*>(p);
        if(!g.matches(data,n))return;
        if(n==3 && data[0]==0x7f && data[2]==0x78)return; // original deadline remains
        const auto who=g.owner; g.owner=None; ++g.completed;
        // A reading is timestamped on complete ECU receipt, never replayed as new.
        if(g.phoneActive && g.requestSize==2 && g.request[0]==1 && n>=3 && data[0]==0x41) {
            if(data[1]==0x0c && n==4)g.sample(g.context,0x0c,uint16_t(data[2])<<8|data[3],g.now);
            if(data[1]==0x0d && n==3)g.sample(g.context,0x0d,data[2],g.now);
        }
        if(g.response)g.response(g.responseContext,g.request,g.requestSize,data,n,who==Phone,g.now);
        if(who==USB)g.host.start(data,n,g.now);
    }
    bool matches(const uint8_t* data,size_t n) const {
        if(owner==None || !n)return false;
        if(n>=3 && data[0]==0x7f)return data[1]==request[0];
        if(n<2 || data[0]!=uint8_t(request[0]+0x40) || data[1]!=request[1])return false;
        return request[0]!=0x22 || (n>=3 && data[2]==request[2]);
    }
    void usb(const Frame& f,uint32_t t) { now=t; host.input(f,t); }
    void can(const Frame& f,uint32_t t) {
        now=t;
        if(owner==None)return;
        const uint8_t kind=f.b[0]>>4;
        // Ignore other/late responses before allocating a receive transaction.
        if(kind==0 && !matches(f.b+1,f.b[0]&15))return;
        if(kind==1 && !matches(f.b+2,6))return;
        ecu.input(f,t);
    }
    void begin(Owner who,const uint8_t* p,size_t n) {
        memcpy(request,p,n); requestSize=n; started=now; owner=who;
        if(!ecu.start(request,n,now))fail();
    }
    void fail() {
        if(response && owner!=None)response(responseContext,request,requestSize,nullptr,0,owner==Phone,now);
        ecu.reset(); owner=None; ++timeouts;
        cooling=true; cooldownUntil=now+250; lastPoll=now;
    }
    void poll(uint32_t t,bool collecting) {
        now=t; phoneActive=collecting;
        host.poll(now); ecu.poll(now);
        if(owner!=None && (ecu.fault || uint32_t(now-started)>=(owner==Phone?200u:900u)))fail();
        if(cooling && int32_t(now-cooldownUntil)>=0)cooling=false;
        if(owner!=None || cooling || host.busy())return;
        // USB gets priority. Phone samples shared USB RPM/speed responses; it
        // only issues its own reads during gaps in desktop requests.
        if(pendingSize) { const auto n=pendingSize; pendingSize=0; begin(USB,pending,n); }
        else if(collecting && uint32_t(now-lastPoll)>=100) {
            uint8_t p[]={1,nextPID}; nextPID=nextPID==0x0c?0x0d:0x0c;
            lastPoll=now; begin(Phone,p,2);
        }
    }
};
// Strict subset of LAWICEL used by Wattune. No config, arbitrary IDs, RTR,
// extended frames, reset, flashing, or binary GVRET commands are accepted.
inline bool parseUSB(const char* line,size_t n,Frame& f) {
    if(n!=21 || memcmp(line,"t7E08",5)!=0)return false;
    for(size_t i=0;i<8;i++) {
        unsigned v=0;
        for(size_t j=0;j<2;j++) {
            const char c=line[5+2*i+j]; unsigned d;
            if(c>='0' && c<='9')d=c-'0';
            else if(c>='A' && c<='F')d=c-'A'+10;
            else if(c>='a' && c<='f')d=c-'a'+10;
            else return false;
            v=(v<<4)|d;
        }
        f.b[i]=v;
    }
    return true;
}
}
