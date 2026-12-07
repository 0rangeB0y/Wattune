#include "wire.h"
using namespace Wattune;

constexpr bool goldenPacket() {
    const auto p=packet(1,1,0x12345678,1,100,0x0C,4000);
    const uint8_t expected[]={0x57,1,1,1,0x78,0x56,0x34,0x12,1,0,0,0,100,0,0,0,0x0C,2,0x0F,0xA0};
    for(size_t i=0;i<packetSize;++i) if(p.bytes[i]!=expected[i]) return false;
    return true;
}
constexpr bool replayAndOverflow() {
    Ring<3> ring;
    if(ring.front()) return false;
    for(uint32_t n=1;n<=5;++n) ring.push(packet(1,1,7,n,n*100,0x0D,30));
    if(ring.dropped!=2 || get32(ring.front()->bytes+8)!=3) return false;
    if(ring.ack(8,3) || ring.ack(7,2) || ring.ack(7,4)) return false;
    if(!ring.ack(7,3) || ring.ack(7,3)) return false;
    if(get32(ring.front()->bytes+8)!=4) return false;
    if(!ring.ack(7,4) || !ring.ack(7,5) || ring.front()) return false;
    ring.push(packet(1,1,7,6,600,0x0D,30)); ring.clear();
    return !ring.front() && ring.dropped==0;
}
static_assert(goldenPacket(), "Firmware packet differs from Python/Swift golden vector");
static_assert(replayAndOverflow(), "Replay/overflow buffer contract failed");
