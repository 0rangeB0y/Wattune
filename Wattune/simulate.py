"""Generate an explicitly simulated phone journal; never connects to hardware."""
import argparse
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import uuid
from protocol import Packet, SAMPLE, STATUS, DEMO, ACTIVE


def demo_journal(path, count=300, drop=(), duplicate=(), reconnect_at=120):
    now = datetime(2026, 12, 7, 17, 0, tzinfo=timezone.utc)
    stream = 0x12345678
    rows = [{"type": "session", "schema": 1, "id": str(uuid.uuid4()),
             "vehicle_profile": "jetta-gli", "label": "Wireless pipeline simulation",
             "created_utc": now.isoformat()}]
    def append(packet, received_tick):
        rows.append({"type": "packet", "received_utc": (now+timedelta(milliseconds=received_tick)).isoformat(),
                     "packet_hex": packet.encode().hex()})
    append(Packet(STATUS, DEMO|ACTIVE, stream, 0, 0), 0)
    for seq in range(1, count+1):
        if seq == reconnect_at:
            append(Packet(STATUS, DEMO|ACTIVE, stream, seq, seq*100), seq*100+1500)
        if seq in drop:
            continue
        pid = 0x0C if seq % 2 else 0x0D
        raw = int((800+(seq % 100)*20)*4).to_bytes(2, "big") if pid == 0x0C else bytes([seq % 90])
        packet = Packet(SAMPLE, DEMO, stream, seq, seq*100, pid, raw)
        append(packet, seq*100+1500)
        if seq in duplicate:
            append(packet, seq*100+1600)
    append(Packet(STATUS, DEMO, stream, count, count*100+10), count*100+1510)
    rows.append({"type": "end", "reason": "stopped"})
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text("".join(json.dumps(row)+"\n" for row in rows), encoding="utf-8")
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    demo_journal(args.output, drop=(51, 52), duplicate=(100, 120))
    print(f"Created simulated data only: {args.output}")
