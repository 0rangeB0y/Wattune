"""Wattune BLE v1. No serial, Bluetooth or vehicle access in this module."""
from dataclasses import dataclass
import struct
from measurements import CATALOG, decode_measurement

SERVICE_UUID = "7bc01000-96ce-4cce-a5a0-8d567b11e001"
DATA_UUID = "7bc01001-96ce-4cce-a5a0-8d567b11e001"
CONTROL_UUID = "7bc01002-96ce-4cce-a5a0-8d567b11e001"
WIRE = struct.Struct("<BBBBIIIBB2s")
SAMPLE, STATUS = 1, 2
DEMO, ACTIVE = 1, 2
START, STOP, RESUME, ACK, DISCARD = 1, 2, 3, 4, 5
CHANNELS = {0x0C: ("rpm", "rpm", 2), 0x0D: ("speed", "km/h", 1)}


@dataclass(frozen=True)
class Packet:
    kind: int
    flags: int
    stream: int
    sequence: int
    tick_ms: int
    pid: int = 0
    raw: bytes = b""
    version: int = 1
    health: bytes = b"\0\0\0\0"

    @property
    def demo(self):
        return bool(self.flags & DEMO)

    def encode(self):
        if self.version == 2:
            payload = self.raw.ljust(4, b'\0') if self.kind == SAMPLE else self.health
            result = struct.pack('<BBBBIII4s', 0x57, 2, self.pid if self.kind == SAMPLE else 0,
                                 self.flags, self.stream, self.sequence, self.tick_ms, payload)
            if Packet.decode(result) != self: raise ValueError('Noncanonical v2 packet')
            return result
        result = WIRE.pack(0x57, 1, self.kind, self.flags, self.stream,
                           self.sequence, self.tick_ms, self.pid, len(self.raw),
                           self.raw.ljust(2, b"\0"))
        if Packet.decode(result) != self:
            raise ValueError("Noncanonical packet")
        return result

    @classmethod
    def decode(cls, data):
        if len(data) != 20:
            raise ValueError("BLE packet must contain exactly 20 bytes")
        if data[1] == 2:
            magic, version, channel, flags, stream, seq, tick, payload = struct.unpack('<BBBBIII4s', data)
            if magic != 0x57 or flags & ~7 or not stream or tick > 86_400_000:
                raise ValueError('Invalid v2 header')
            if channel:
                if channel not in CATALOG or flags & ~DEMO or not seq: raise ValueError('Invalid v2 measurement')
                width = CATALOG[channel]['width']
                if any(payload[width:]): raise ValueError('Nonzero v2 padding')
                decode_measurement(channel, payload[:width])
                return cls(SAMPLE,flags,stream,seq,tick,channel,payload[:width],version=2)
            if payload[0] > 4 or int.from_bytes(payload[1:3],'little') > 2048:
                raise ValueError('Invalid v2 health status')
            return cls(STATUS,flags,stream,seq,tick,version=2,health=payload)
        magic, version, kind, flags, stream, seq, tick, pid, width, raw = WIRE.unpack(data)
        if magic != 0x57 or version != 1 or kind not in (SAMPLE, STATUS) or flags & ~3 or stream == 0 or tick > 86_400_000:
            raise ValueError("Unknown BLE packet version, flags or stream")
        if kind == SAMPLE:
            if pid not in CHANNELS or width != CHANNELS[pid][2] or seq == 0 or flags & ACTIVE:
                raise ValueError("Unsupported sample")
            if any(raw[width:]):
                raise ValueError("Nonzero packet padding")
        elif pid or width or any(raw):
            raise ValueError("Malformed status")
        return cls(kind, flags, stream, seq, tick, pid, raw[:width])

    def reading(self):
        if self.kind != SAMPLE:
            raise ValueError("Status is not a measurement")
        if self.version == 2: return decode_measurement(self.pid,self.raw)
        key, unit, _ = CHANNELS[self.pid]
        value = int.from_bytes(self.raw, "big") / 4 if self.pid == 0x0C else self.raw[0]
        return key, unit, value


def control(op, stream=0, sequence=0, version=1):
    if version not in (1,2) or op not in ((START, STOP, RESUME, ACK, DISCARD,6,8) if version==2 else (START, STOP, RESUME, ACK, DISCARD)) or not 0 <= stream <= 0xFFFFFFFF or not 0 <= sequence <= 0xFFFFFFFF:
        raise ValueError("Invalid control")
    if op in (START, STOP, ACK, DISCARD,6,8) and stream == 0:
        raise ValueError("Control needs the current stream")
    if op==6 and sequence not in (200,400):raise ValueError('Unsupported stress rate')
    if op==8 and sequence>100:raise ValueError('Invalid phone file percentage')
    return struct.pack("<BBII", version, op, stream, sequence)
