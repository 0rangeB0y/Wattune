#pragma once
#include "isotp.h"
namespace Wattune {
// Address facts: github.com/ConnorHowell/vag-uds-ids (ODIS-derived community list).
// Candidate coverage, NOT a decoded gateway installation list or all-VAG promise.
struct FaultModule { const char* name; uint16_t tx,rx; };
constexpr FaultModule faultModules[]={
 {"Engine",0x7e0,0x7e8},{"Gateway",0x710,0x77a},
 {"ABS_brakes",0x713,0x77d},{"Instruments",0x714,0x77e},
 {"Airbags",0x715,0x77f},{"Steering_assist",0x712,0x77c},
 {"Central_electrics",0x70e,0x778},{"HVAC",0x746,0x7b0},
 {"Access_start",0x732,0x79c},{"Steering_column",0x70c,0x776},
 {"Driver_door",0x74a,0x7b4},{"Passenger_door",0x74b,0x7b5},
 {"Rear_driver_door",0x73e,0x7a8},{"Rear_passenger_door",0x73f,0x7a9},
 {"Infotainment",0x773,0x7dd},{"Sound_system",0x76f,0x7d9},
 {"Parking_aid",0x70a,0x774},{"Lane_change_assist",0x74e,0x7b8},
 {"Front_driver_assist",0x74f,0x7b9},{"Adaptive_cruise",0x757,0x7c1},
 {"Rear_camera",0x769,0x7d3},{"Headlamp_control",0x754,0x7be},
 {"Damper_control",0x772,0x7dc},{"Sound_actuator",0x71c,0x786},
 {"Tire_pressure",0x70b,0x775},{"Parking_brake",0x752,0x7bc},
 {"Telematics",0x767,0x7d1}
};
constexpr size_t faultModuleCount=sizeof(faultModules)/sizeof(faultModules[0]);
// Independent diagnostic transport; USB/phone telemetry is excluded while active.
struct FaultScan {
 using Send=bool(*)(void*,uint16_t,const Frame&);
 using Result=void(*)(void*,int,const uint8_t*,size_t,const uint8_t*,size_t,const char*);
 Send send;Result result;void* context; IsoTPBuffer<4095> ecu;
 bool active=false,waiting=false; unsigned step=0; int module=0;
 uint32_t now=0,started=0,due=0;uint8_t request[3]{};size_t requestSize=0;
 FaultScan(Send s,Result r,void* c):send(s),result(r),context(c),ecu(transmit,receive,this){}
 static bool transmit(void* p,const Frame& f) {
  auto& s=*static_cast<FaultScan*>(p);return s.send(s.context,faultModules[s.module].tx,f);
 }
 static bool readOnly(const uint8_t* p,size_t n) {
  if(n==1)return p[0]==3||p[0]==7||p[0]==10;
  if(n==2)return p[0]==1&&(p[1]==12||p[1]==13||p[1]==1);
  if(n==3&&p[0]==0x19)return (p[1]==1||p[1]==2)&&p[2]==0xaf;
  return n==3&&p[0]==0x22&&p[1]==0xf1&&(p[2]==0x87||p[2]==0x89);
 }
 bool matches(const uint8_t* p,size_t n) const {
  if(!waiting||!n)return false;
  if(n>=3&&p[0]==0x7f)return p[1]==request[0];
  if(p[0]!=uint8_t(request[0]+0x40))return false;
  if(requestSize==1)return true;
  if(n<2||p[1]!=request[1])return false;
  return request[0]!=0x22||(n>=3&&p[2]==request[2]);
 }
 static void receive(void* p,const uint8_t* b,size_t n) {
  auto& s=*static_cast<FaultScan*>(p);if(!s.matches(b,n))return;
  if(n==3&&b[0]==0x7f&&b[2]==0x78)return; // bounded original deadline
  s.finish(b,n,b[0]==0x7f?"rejected":"ok");
 }
 void finish(const uint8_t* p,size_t n,const char* state) {
  const bool guard=step<4 || (step>=8&&(step-8)%3==0);
  bool valid=state[0]=='o';
  if(guard) {
   if(request[0]==1)valid=valid&&((request[1]==12&&n==4&&p[2]==0&&p[3]==0)||(request[1]==13&&n==3&&p[2]==0));
   else {
    const char* want=request[2]==0x87?"5G0906259Q":"0007";size_t z=n;
    while(z>3&&(p[z-1]==0||p[z-1]==' '))--z;
    valid=valid&&z==strlen(want)+3&&!memcmp(p+3,want,strlen(want));
   }
  }
  result(context,guard?-1:module,request,requestSize,p,n,guard&&!valid?"precondition_failed":state);
  waiting=false;ecu.reset();++step;due=now+120;
  if(guard&&!valid)active=false;
  if(step>=8+faultModuleCount*3)active=false;
 }
 bool start(uint32_t t) {
  if(active)return false;ecu.reset();active=true;waiting=false;step=0;module=0;now=due=t;return true;
 }
 void input(uint16_t id,const Frame& f,uint32_t t) {
  now=t;if(!active||!waiting||id!=faultModules[module].rx)return;
  auto kind=f.b[0]>>4;
  if(kind==0&&!matches(f.b+1,f.b[0]&15))return;
  if(kind==1&&!matches(f.b+2,6))return;
  ecu.input(f,t);
 }
 void poll(uint32_t t) {
  now=t;if(!active)return;ecu.poll(t);
  if(waiting) {if(ecu.fault||uint32_t(t-started)>=1600)finish(nullptr,0,ecu.fault?"transport_error":"no_response");return;}
  if(int32_t(t-due)<0)return;
  module=0;requestSize=2;request[0]=1;request[1]=12;
  if(step==1)request[1]=13;
  else if(step==2||step==3) {request[0]=0x22;request[1]=0xf1;request[2]=step==2?0x87:0x89;requestSize=3;}
  else if(step==4)request[1]=1;
  else if(step>=5&&step<8) {requestSize=1;request[0]=step==5?3:step==6?7:10;}
  else if(step>=8) {
   unsigned phase=(step-8)%3;
   if(phase==0)request[1]=13; // fresh speed check before each module, via engine
   else {module=(step-8)/3;requestSize=3;request[0]=0x19;request[1]=phase;request[2]=0xaf;}
  }
  if(!readOnly(request,requestSize)){active=false;return;}
  waiting=true;started=t;if(!ecu.start(request,requestSize,t))finish(nullptr,0,"transport_error");
 }
};
}
