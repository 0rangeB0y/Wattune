"""Wattune BLE v1. No serial, Bluetooth or vehicle access in this module."""
from dataclasses import dataclass
import struct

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

    @property
    def demo(self):
        return bool(self.flags & DEMO)

    def encode(self):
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
        key, unit, _ = CHANNELS[self.pid]
        value = int.from_bytes(self.raw, "big") / 4 if self.pid == 0x0C else self.raw[0]
        return key, unit, value


def control(op, stream=0, sequence=0):
    if op not in (START, STOP, RESUME, ACK, DISCARD) or not 0 <= stream <= 0xFFFFFFFF or not 0 <= sequence <= 0xFFFFFFFF:
        raise ValueError("Invalid control")
    if op in (START, STOP, ACK, DISCARD) and stream == 0:
        raise ValueError("Control needs the current stream")
    return struct.pack("<BBII", 1, op, stream, sequence)
