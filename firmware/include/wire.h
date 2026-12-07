#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

namespace Wattune {
constexpr size_t packetSize = 20;
struct Packet { uint8_t bytes[packetSize] = {}; };
constexpr void put32(uint8_t* p, uint32_t n) {
    for (unsigned i = 0; i < 4; ++i) p[i] = uint8_t(n >> (8*i));
}
constexpr uint32_t get32(const uint8_t* p) {
    return uint32_t(p[0]) | uint32_t(p[1])<<8 | uint32_t(p[2])<<16 | uint32_t(p[3])<<24;
}
constexpr Packet packet(uint8_t kind, uint8_t flags, uint32_t stream,
                     uint32_t seq, uint32_t tick, uint8_t pid=0, uint16_t value=0) {
    Packet p{};
    p.bytes[0]=0x57; p.bytes[1]=1; p.bytes[2]=kind; p.bytes[3]=flags;
    put32(p.bytes+4, stream); put32(p.bytes+8, seq); put32(p.bytes+12, tick);
    p.bytes[16]=pid;
    if (pid==0x0C) { p.bytes[17]=2; p.bytes[18]=value>>8; p.bytes[19]=value&255; }
    if (pid==0x0D) { p.bytes[17]=1; p.bytes[18]=value&255; }
    return p;
}
template<size_t Capacity> class Ring {
    Packet data[Capacity]{};
    size_t head=0, count=0;
public:
    uint32_t dropped=0;
    constexpr void clear() { head=count=0; dropped=0; }
    constexpr void push(const Packet& p) {
        if (count==Capacity) { head=(head+1)%Capacity; --count; ++dropped; }
        data[(head+count)%Capacity]=p; ++count;
    }
    constexpr const Packet* front() const { return count ? &data[head] : nullptr; }
    constexpr bool ack(uint32_t stream, uint32_t seq) {
        const Packet* p=front();
        if (!p || get32(p->bytes+4)!=stream || get32(p->bytes+8)!=seq) return false;
        head=(head+1)%Capacity; --count; return true;
    }
};
}
