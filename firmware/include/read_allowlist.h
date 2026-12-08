#pragma once
#include <stdint.h>
#include <stddef.h>
namespace Wattune {
// Matches Wattune desktop documented read-only channels. No write services.
constexpr bool allowedRead(const uint8_t* p,size_t n) {
    if(n==2) {
        if(p[0]==9)return p[1]==2;
        if(p[0]==6)return p[1]==0xa0 || (p[1]>=0xa2 && p[1]<=0xa5);
        if(p[0]!=1)return false;
        switch(p[1]) {
        case 0x00:
        case 0x01:
        case 0x04:
        case 0x05:
        case 0x06:
        case 0x07:
        case 0x0b:
        case 0x0c:
        case 0x0d:
        case 0x0e:
        case 0x0f:
        case 0x11:
        case 0x20:
        case 0x2f:
        case 0x33:
        case 0x3c:
        case 0x40:
        case 0x42:
        case 0x43:
        case 0x45:
        case 0x46:
        case 0x4c:
        case 0x5c:
        case 0x60:
        case 0x62:
        case 0x63:
        case 0x80:
        case 0xa0:
        case 0xc0:
            return true;
        default:return false;
        }
    }
    if(n<3 || n>17 || !(n&1) || p[0]!=0x22)return false;
    for(size_t i=1;i<n;i+=2) {
        const unsigned did=(unsigned(p[i])<<8)|p[i+1];
        switch(did) {
        case 0x1070:
        case 0x10c0:
        case 0x13a0:
        case 0x2004:
        case 0x200a:
        case 0x200b:
        case 0x200c:
        case 0x200d:
        case 0x201a:
        case 0x201e:
        case 0x2025:
        case 0x2027:
        case 0x2028:
        case 0x2029:
        case 0x202a:
        case 0x202f:
        case 0x2032:
        case 0x209a:
        case 0x20ba:
        case 0x210f:
        case 0x2904:
        case 0x2932:
        case 0x293b:
        case 0x39a2:
        case 0x39a3:
        case 0x39c0:
        case 0x39c1:
        case 0x437c:
        case 0x4380:
        case 0xf187:
        case 0xf189:
        case 0xf190:
        case 0xf191:
        case 0xf197:
        case 0xf19e:
        case 0xf40c:
        case 0xf444:
            break;
        default:return false;
        }
        for(size_t j=1;j<i;j+=2)if(p[j]==p[i] && p[j+1]==p[i+1])return false;
    }
    return true;
}
}
