#pragma once
#include "fault_scan.h"
#include <stdio.h>
namespace Wattune {
// Compact immutable result, fetched through paged encrypted GATT reads.
// Never treat a failed/omitted/truncated module as a clean scan.
struct FaultReport {
 struct Code {uint32_t raw;uint8_t module,status,mask,kind;};
 Code codes[256]{};size_t count=0;bool truncated=false;
 uint8_t states[faultModuleCount]{};uint8_t obd[3]{};int mil=-1;
 char json[24576]{};size_t length=0;
 void reset(){count=0;truncated=false;length=0;mil=-1;memset(states,0,sizeof(states));memset(obd,0,sizeof(obd));}
 void add(int module,uint32_t raw,uint8_t status,uint8_t mask,uint8_t kind){
  if(count==256){truncated=true;return;}codes[count++]={raw,uint8_t(module),status,mask,kind};
 }
 void accept(int m,const uint8_t* req,size_t rn,const uint8_t* data,size_t n,const char* state){
  if(m<0)return;
  bool ok=!strcmp(state,"ok");
  if(rn==2&&req[0]==1&&req[1]==1&&ok&&n==6)mil=(data[2]&128)?1:0;
  if(rn==1){
   int slot=req[0]==3?0:req[0]==7?1:2;
   if(!ok||n<2||n<size_t(2+2*data[1])){obd[slot]=3;return;}
   for(size_t i=2+2*data[1];i<n;i++)if(data[i]){obd[slot]=3;return;}
   obd[slot]=1;for(size_t i=2;i<size_t(2+2*data[1]);i+=2)add(m,(uint32_t(data[i])<<8)|data[i+1],0,0,slot+1);
  }
  if(rn==3&&req[0]==0x19&&req[1]==2){
   if(!ok){states[m]=!strcmp(state,"no_response")?2:3;return;}
   if(n<3||data[0]!=0x59||data[1]!=2||(n-3)%4){states[m]=3;return;}
   states[m]=1;for(size_t i=3;i<n;i+=4)if(data[i+3]&data[2]&0xaf)
    add(m,(uint32_t(data[i])<<16)|(uint32_t(data[i+1])<<8)|data[i+2],data[i+3],data[2],0);
  }
 }
 void build(bool finished){
  length=snprintf(json,sizeof(json),"{\"finished\":%s,\"truncated\":%s,\"mil\":%d,\"obd\":[%u,%u,%u],\"modules\":[",finished?"true":"false",truncated?"true":"false",mil,obd[0],obd[1],obd[2]);
  for(size_t i=0;i<faultModuleCount;i++)length+=snprintf(json+length,sizeof(json)-length,"%s{\"name\":\"%s\",\"state\":%u}",i?",":"",faultModules[i].name,states[i]);
  length+=snprintf(json+length,sizeof(json)-length,"],\"codes\":[");
  for(size_t i=0;i<count;i++){auto c=codes[i];length+=snprintf(json+length,sizeof(json)-length,"%s{\"module\":%u,\"raw\":%lu,\"status\":%u,\"mask\":%u,\"kind\":%u}",i?",":"",c.module,(unsigned long)c.raw,c.status,c.mask,c.kind);}
  length+=snprintf(json+length,sizeof(json)-length,"]}");
 }
};
}
