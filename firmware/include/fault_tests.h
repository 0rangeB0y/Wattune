#pragma once
#include "fault_scan.h"
#include "fault_report.h"
namespace Wattune {
struct FaultFixture {
 unsigned sent=0,rows=0;bool violation=false,guardFailed=false;
 FaultScan scan;
 FaultFixture():scan(send,result,this){}
 static bool send(void* p,uint16_t id,const Frame& f) {
  auto& t=*static_cast<FaultFixture*>(p);++t.sent;
  bool known=false;for(const auto& m:faultModules)if(m.tx==id)known=true;
  if(!known||(f.b[0]>>4==0&&!FaultScan::readOnly(f.b+1,f.b[0])))t.violation=true;
  return true;
 }
 static void result(void* p,int,const uint8_t*,size_t,const uint8_t*,size_t,const char* status) {
  auto& t=*static_cast<FaultFixture*>(p);++t.rows;t.guardFailed=!strcmp(status,"precondition_failed");
 }
};
inline int runFaultTests(unsigned& checks) {
 #define FCHECK(e) do {++checks;if(!(e))return __LINE__;}while(0)
 for(unsigned s=0;s<256;s++) {uint8_t b[]={uint8_t(s)};FCHECK(FaultScan::readOnly(b,1)==(s==3||s==7||s==10));}
 for(unsigned sub=0;sub<256;sub++) {uint8_t b[]={0x19,uint8_t(sub),0xaf};FCHECK(FaultScan::readOnly(b,3)==(sub==1||sub==2));}
 auto* fixture=new FaultFixture;auto& t=*fixture;t.scan.start(0);
 uint32_t now=0;
 for(unsigned step=0;step<8+faultModuleCount*3;step++) {
  t.scan.poll(now);FCHECK(t.scan.waiting);
  uint8_t response[32]{};size_t n=0;auto* req=t.scan.request;
  if(req[0]==1){response[0]=0x41;response[1]=req[1];n=req[1]==12?4:req[1]==13?3:6;}
  else if(req[0]==0x22){response[0]=0x62;response[1]=req[1];response[2]=req[2];const char* text=req[2]==0x87?"5G0906259Q":"0007";n=3+strlen(text);memcpy(response+3,text,n-3);}
  else if(req[0]==0x19){response[0]=0x59;response[1]=req[1];response[2]=0xff;response[3]=1;n=req[1]==1?6:7;}
  else {response[0]=req[0]+0x40;n=2;}
  Frame unrelated{{2,0x7f,0x2e}};t.scan.input(0x123,unrelated,now);FCHECK(t.scan.waiting);
  FaultScan::receive(&t.scan,response,n);FCHECK(!t.scan.waiting&&!t.guardFailed);
  now+=130;
 }
 FCHECK(!t.scan.active&&!t.violation&&t.rows==8+faultModuleCount*3);
 t.scan.start(now);t.scan.poll(now);uint8_t moving[]={0x41,12,0x10,0};FaultScan::receive(&t.scan,moving,4);
 FCHECK(!t.scan.active&&t.guardFailed);
 t.scan.start(now);t.scan.poll(now);t.scan.poll(now+1600);FCHECK(!t.scan.active&&t.guardFailed);
 // Multi-frame DTC transport, including sequence failure and explicit oversize.
 t.scan.start(0);t.scan.step=9;t.scan.poll(0); // engine 19 01
 t.scan.waiting=false;t.scan.ecu.reset();t.scan.step=10;t.scan.poll(130); // engine 19 02
 Frame ff{{0x10,11,0x59,2,0xff,1,2,3}},cf{{0x21,9,4,5,6,8}};
 t.scan.input(0x7e8,ff,131);FCHECK(t.scan.ecu.rxSize==11);
 t.scan.input(0x7e8,cf,132);FCHECK(!t.scan.waiting&&t.scan.step==11);
 delete fixture;
 auto* report=new FaultReport;report->reset();
 uint8_t req[]={0x19,2,0xaf},records[]={0x59,2,0x19,3,0,0x39,9,3,0,0x30,0x10};
 report->accept(11,req,3,records,sizeof(records),"ok");
 FCHECK(report->count==1&&report->codes[0].raw==0x030039&&report->states[11]==1);
 report->accept(6,req,3,nullptr,0,"no_response");FCHECK(report->states[6]==2);
 for(unsigned i=0;i<300;i++)report->add(26,0xffffff,255,255,3);
 report->build(true);FCHECK(report->truncated&&report->count==256&&report->length<sizeof(report->json)&&report->json[report->length-1]=='}');
 delete report;
 #undef FCHECK
 return 0;
}
}
