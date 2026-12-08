#pragma once
#include "isotp.h"
#include "measurements.h"
namespace Wattune {
// In-process ECU for USB integration tests. This build NEVER initializes CAN.
// Synthetic readings remain marked DEMO in BLE and in imported phone files.
struct BenchECU {
    IsoTP peer;
    bool badIdentity=false; uint8_t maxDIDs=8; unsigned measurementRequests=0;
    Frame queue[32]{}; size_t head=0,count=0;
    uint32_t now=0; uint8_t response[128]{}; size_t size=0; uint32_t due=0;
    BenchECU():peer(send,request,this) {}
    static bool send(void* p,const Frame& f) {
        auto& e=*static_cast<BenchECU*>(p);
        if(e.count==32)return false;
        e.queue[(e.head+e.count)%32]=f; ++e.count; return true;
    }
    static void request(void* p,const uint8_t* data,size_t n) {
        auto& e=*static_cast<BenchECU*>(p); auto* r=e.response; e.size=0;
        if(data[0]==1 && n==2) {
            r[0]=0x41;r[1]=data[1];
            for(const auto& m:measurements)if(m.service==1 && m.address==data[1]) {
                e.size=2+m.width;memset(r+2,0,m.width);
                if(m.width==1)r[2]=80;
            }
            if(data[1]==12) {r[2]=0x0c;r[3]=0x80;e.size=4;}
            if(data[1]==13)r[2]=25;
            if((data[1]&31)==0) {memset(r+2,0xff,4);e.size=6;}
        } else if(data[0]==9 && n==2) {
            r[0]=0x49;r[1]=2;r[2]=1;memcpy(r+3,"TESTBENCH00000000",17);e.size=20;
        } else if(data[0]==0x22) {
            const char* identity=nullptr;unsigned did=unsigned(data[1])<<8|data[2];
            if(n==3) {
                switch(did) {
                    case 0xf187:identity=e.badIdentity?"WRONG":"5G0906259Q";break;
                    case 0xf189:identity="0007";break;
                    case 0xf191:identity="06K907425J";break;
                    case 0xf19e:identity="EV_ECM20TFS0205G0906259Q";break;
                    case 0xf190:identity="TESTBENCH00000000";break;
                    case 0xf197:identity="2.0 TFSI";break;
                }
            }
            r[0]=0x62;e.size=1;
            if(identity) {r[1]=data[1];r[2]=data[2];e.size=3+strlen(identity);memcpy(r+3,identity,strlen(identity));}
            else {
                ++e.measurementRequests;
                if((n-1)/2>e.maxDIDs) {r[0]=0x7f;r[1]=0x22;r[2]=0x31;e.size=3;}
                else for(size_t i=1;i+1<n;i+=2) {r[e.size++]=data[i];r[e.size++]=data[i+1];r[e.size++]=0x12;r[e.size++]=0x34;}
            }
        } else if(data[0]==6) {
            r[0]=0x46;
            if(data[1]==0xa0) {r[1]=0xa0;r[2]=0x78;r[3]=r[4]=r[5]=0;e.size=6;}
            else {
                e.size=1;
                for(unsigned tid=0x0b;tid<=0x0c;tid++) {
                    uint8_t record[]={data[1],uint8_t(tid),0x24,0,2,0,0,0xff,0xff};
                    memcpy(r+e.size,record,9);e.size+=9;
                }
            }
        }
        e.due=e.now+10;
    }
    void input(const Frame& f,uint32_t t) {now=t;peer.input(f,t);}
    void poll(uint32_t t) {now=t;peer.poll(t);if(size && int32_t(t-due)>=0 && !peer.busy()) {size_t n=size;size=0;peer.start(response,n,t);}}
    bool pop(Frame& f) {if(!count)return false;f=queue[head];head=(head+1)%32;--count;return true;}
};
}
