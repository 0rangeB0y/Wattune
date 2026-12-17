#pragma once
#include "gateway.h"
#include "measurements.h"

namespace Wattune {
// Read-only scheduler. ECU software must match before any autonomous VW reads.
struct Collector {
    using Output=void (*)(void*,uint8_t,const uint8_t*,size_t,uint32_t);
    Gateway& gateway; Output output; void* context;
    struct Job { uint8_t ids[8]{}; uint8_t count=0,failures=0; uint32_t due=0,period=1000; bool disabled=false; };
    Job jobs[96]{}; size_t count=0,cursor=0;
    uint8_t identity=0,discovery=0; uint32_t support[4]{},monitorSupport=0;
    bool enabled=false,awaiting=false,backpressure=false; int pendingJob=-1;
    uint32_t priorityPeriod=0,lastSpeed=0,lastMoving=0;
    // The queue contains unacknowledged readings. Keep space for an entire
    // in-flight batch and use hysteresis so one ACK cannot toggle the mode.
    void updateQueue(size_t depth) {
        backpressure=depth>=1984;
        if(depth>=1024)priorityPeriod=500;
        else if(depth>=512)priorityPeriod=250;
        else if(depth<=256)priorityPeriod=0;
    }
    bool contactExpired(uint32_t now,uint32_t lastContact) const {
        const auto silence=uint32_t(now-lastContact);
        if(silence<=60000)return false;
        // A bounded extension only for an already running, recently moving car.
        // No discovery, stationary start, stale engine data or simulation.
        return silence>=180000 || !enabled || identity!=2 || !lastRPM || !lastSpeed ||
            !lastMoving || rpm<500 || uint32_t(now-lastRPM)>1500 ||
            uint32_t(now-lastSpeed)>1500 || uint32_t(now-lastMoving)>30000;
    }
    uint32_t failures=0,lastRPM=0,lastAir=0,lastEstimate=0; float rpm=0,air=0;
    static constexpr uint16_t identityDIDs[4]={0xf187,0xf189,0xf191,0xf19e};
    static const char* expected(size_t i) {
        static const char* names[]={"5G0906259Q","0007","06K907425J","EV_ECM20TFS0205G0906259Q"};return names[i];
    }
    Collector(Gateway& g,Output o,void* c):gateway(g),output(o),context(c) {}
    void reset() { count=cursor=0;identity=1;discovery=0;awaiting=false;pendingJob=-1;failures=0;
        priorityPeriod=lastSpeed=lastMoving=0;backpressure=false;
        memset(support,0,sizeof(support));monitorSupport=0;lastRPM=lastAir=lastEstimate=0;rpm=air=0; }
    bool supported(uint16_t pid) const { return pid && pid<=128 && (support[(pid-1)/32] & (1u<<(31-((pid-1)%32)))); }
    void build() {
        count=0;
        for(const auto& m:measurements) {
            if(!m.service || (m.service==1 && !supported(m.address)) || (m.service!=1 && identity!=2))continue;
            if(m.service==6 && !(monitorSupport & (1u<<(31-(m.address-0xa1)))))continue;
            Job* target=nullptr;
            for(size_t i=0;i<count;i++) {
                const auto* first=measurement(jobs[i].ids[0]);
                if(m.service==0x22 && first->service==0x22 && jobs[i].period==m.period && jobs[i].count<8)target=&jobs[i];
                if(m.service==6 && first->service==6 && first->address==m.address)target=&jobs[i];
                if(target)break;
            }
            if(!target) { if(count==96)return;target=&jobs[count++];*target=Job{};target->period=m.period; }
            target->ids[target->count++]=m.id;
        }
    }
    void emit(const Measurement& m,const uint8_t* raw,uint32_t now) {
        output(context,m.id,raw,m.width,now);
        unsigned value=m.width>=2 ? unsigned(raw[0])<<8|raw[1] : raw[0];
        if(m.id==2) {lastSpeed=now;if(value)lastMoving=now;}
        if((m.service==1 && m.address==12)||(m.service==0x22 && m.address==0xf40c)) {rpm=value*.25f;lastRPM=now;}
        if(m.service==0x22 && m.address==0x2032) {air=value;lastAir=now;}
        if(!priorityPeriod && rpm>=400 && lastRPM && lastAir && uint32_t(now-lastRPM)<=2000 && uint32_t(now-lastAir)<=2000 &&
           (lastRPM>lastAir?lastRPM-lastAir:lastAir-lastRPM)<=1000 && uint32_t(now-lastEstimate)>=1000) {
            float estimate=air*(1000000.f/120.f)/rpm;uint32_t bits;memcpy(&bits,&estimate,4);
            uint8_t bytes[]={uint8_t(bits>>24),uint8_t(bits>>16),uint8_t(bits>>8),uint8_t(bits)};
            output(context,62,bytes,4,now);lastEstimate=now;
        }
    }
    bool decode(const uint8_t* req,size_t rn,const uint8_t* data,size_t n,uint32_t now) {
        if(!data || n<2 || data[0]!=uint8_t(req[0]+0x40))return false;
        if(req[0]==1) {
            for(const auto& m:measurements)if(m.service==1 && m.address==req[1]) {
                if(n!=size_t(m.width)+2 || data[1]!=req[1])return false;emit(m,data+2,now);return true;
            }
        } else if(req[0]==0x22 && identity==2) {
            // Validate every ID/width before publishing any part of a batch.
            size_t offset=1;
            for(size_t i=1;i+1<rn;i+=2) {
                const Measurement* found=nullptr;
                for(const auto& m:measurements)if(m.service==0x22 && m.address==(unsigned(req[i])<<8|req[i+1]))found=&m;
                if(!found || offset+2+found->width>n || data[offset]!=req[i] || data[offset+1]!=req[i+1])return false;
                offset+=2+found->width;
            }
            if(offset!=n)return false;
            offset=1;
            for(size_t i=1;i+1<rn;i+=2)for(const auto& m:measurements)if(m.service==0x22 && m.address==(unsigned(req[i])<<8|req[i+1])) {
                emit(m,data+offset+2,now);offset+=2+m.width;break;
            }
            return true;
        } else if(req[0]==6 && identity==2 && n>1 && (n-1)%9==0) {
            bool seen[256]{};bool found=false;
            for(size_t at=1;at<n;at+=9) {
                if(data[at]!=req[1] || seen[data[at+1]])return false;seen[data[at+1]]=true;
                if((data[at+1]==0x0b || data[at+1]==0x0c) && data[at+2]!=0x24)return false;
            }
            for(size_t at=1;at<n;at+=9)for(const auto& m:measurements)
                if(m.service==6 && m.address==req[1] && m.tid==data[at+1]) {emit(m,data+at+3,now);found=true;}
            return found;
        }
        return false;
    }
    void receive(const uint8_t* req,size_t rn,const uint8_t* data,size_t n,bool phone,uint32_t now) {
        if(!enabled)return;
        if(phone && !awaiting)return; // discard replies from an older recording
        if(phone && pendingJob<0) {
            awaiting=false;
            if(discovery<4) {
                bool matches=data && n>=3 && data[0]==0x62 && data[1]==req[1] && data[2]==req[2];
                if(matches) {
                    size_t a=3,b=n;while(a<b && (data[a]==0 || data[a]==' '))++a;while(b>a && (data[b-1]==0 || data[b-1]==' '))--b;
                    matches=strlen(expected(discovery))==b-a && !memcmp(data+a,expected(discovery),b-a);
                }
                if(!matches) {identity=(data && n && data[0]==0x62)?3:4;discovery=4;}
                else if(++discovery==4)identity=2;
            } else if(discovery<8) {
                if(data && n==6 && data[0]==0x41 && data[1]==req[1])
                    support[discovery-4]=uint32_t(data[2])<<24|uint32_t(data[3])<<16|uint32_t(data[4])<<8|data[5];
                ++discovery;
            } else {
                if(data && n==6 && data[0]==0x46 && data[1]==0xa0)
                    monitorSupport=uint32_t(data[2])<<24|uint32_t(data[3])<<16|uint32_t(data[4])<<8|data[5];
                ++discovery;build();
            }
            return;
        }
        const bool good=decode(req,rn,data,n,now);
        if(!phone)return;
        awaiting=false;auto& job=jobs[pendingJob];
        if(good) {job.failures=0;return;}
        ++failures;
        if(req[0]==0x22 && job.count>1) {
            const Job previous=job;job.disabled=true;
            const size_t group=previous.count>3?3:1;
            for(size_t i=0;i<previous.count && count<96;i+=group) {
                auto& child=jobs[count++];child=Job{};child.period=previous.period;child.due=now+125;
                for(size_t j=i;j<previous.count && j<i+group;j++)child.ids[child.count++]=previous.ids[j];
            }
        } else {
            job.due=now+5000;
            if(++job.failures>=3 || (data && n==3 && data[0]==0x7f && (data[2]==0x31 || data[2]==0x12)))job.disabled=true;
        }
    }
    void poll(uint32_t now) {
        if(!enabled || awaiting || backpressure || gateway.owner!=Gateway::None || gateway.cooling || gateway.pendingSize || gateway.host.busy())return;
        uint8_t req[17]{};size_t length=0;
        pendingJob=-1;
        if(discovery<4) {req[0]=0x22;req[1]=identityDIDs[discovery]>>8;req[2]=identityDIDs[discovery];length=3;}
        else if(discovery<8) {req[0]=1;req[1]=(discovery-4)*0x20;length=2;}
        else if(discovery==8) {
            if(identity!=2) {++discovery;build();return;}
            req[0]=6;req[1]=0xa0;length=2;
        } else {
            for(size_t j=0;j<count;j++) {
                size_t i=(cursor+j)%count;auto& job=jobs[i];if(job.disabled || int32_t(now-job.due)<0)continue;
                if(priorityPeriod && job.ids[0]!=1 && job.ids[0]!=2)continue;
                const auto* first=measurement(job.ids[0]);req[0]=first->service;
                if(first->service==0x22) {
                    length=1;for(size_t k=0;k<job.count;k++) {const auto* m=measurement(job.ids[k]);req[length++]=m->address>>8;req[length++]=m->address;}
                } else {req[1]=first->address;length=2;}
                pendingJob=i;job.due=now+(priorityPeriod?priorityPeriod:job.period);cursor=(i+1)%count;break;
            }
        }
        if(!length)return;
        if(!allowedRead(req,length)) {++failures;return;}
        awaiting=true;gateway.now=now;gateway.begin(Gateway::Phone,req,length);
    }
};
}
