"""Validate phone journals and atomically publish ordinary Wattune recording files.

Simulation imports are opt-in and must use a separate demo directory.
No networking, adapter access, executable deserialization or vehicle commands.
"""
import argparse
from contextlib import contextmanager
import csv
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile
import uuid

from protocol import Packet, SAMPLE, STATUS, ACTIVE

MAX_BYTES = 64 * 1024 * 1024


def utc(value):
    if not isinstance(value, str):
        raise ValueError("Missing timestamp")
    result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if result.tzinfo is None:
        raise ValueError("Timestamps need a timezone")
    return result.astimezone(timezone.utc)


def read_journal(path):
    path = Path(path)
    if path.stat().st_size > MAX_BYTES:
        raise ValueError("Recording exceeds the 64 MB import limit")
    header, anchor, stream, demo, footer = None, None, None, None, None
    last_seq, last_tick, produced, gaps, duplicates = 0, -1, 0, 0, 0
    seen = {}
    events = []
    last_status = None
    digest = hashlib.sha256()
    total_bytes = 0
    with path.open("rb") as handle:
        while True:
            raw_line = handle.readline(8193)
            if not raw_line:
                break
            if len(raw_line) > 8192 or not raw_line.endswith(b"\n"):
                raise ValueError("Incomplete or oversized journal line; retain the original for recovery")
            total_bytes += len(raw_line)
            if total_bytes > MAX_BYTES:
                raise ValueError("Recording grew beyond the 64 MB import limit")
            digest.update(raw_line)
            row = json.loads(raw_line)
            if not isinstance(row, dict) or footer is not None:
                raise ValueError("Unexpected content after recording end")
            if header is None:
                if row.get("type") != "session" or row.get("schema") != 1 or row.get("vehicle_profile") != "jetta-gli":
                    raise ValueError("Unsupported recording header or vehicle profile")
                uuid.UUID(row["id"])
                if not isinstance(row.get("label"), str) or not 1 <= len(row["label"]) <= 80:
                    raise ValueError("Invalid recording name")
                utc(row["created_utc"])
                header = row
                continue
            if row.get("type") == "end":
                if row.get("reason") not in ("stopped", "interrupted"):
                    raise ValueError("Invalid ending")
                footer = row
                continue
            if row.get("type") != "packet" or not re.fullmatch(r"[0-9a-fA-F]{40}", row.get("packet_hex", "")):
                raise ValueError("Invalid packet record")
            received = utc(row["received_utc"])
            packet = Packet.decode(bytes.fromhex(row["packet_hex"]))
            if stream is None:
                if packet.kind != STATUS:
                    raise ValueError("A status timestamp must precede the first sample")
                stream, demo = packet.stream, packet.demo
                anchor = (received, packet.tick_ms)
            if packet.stream != stream or packet.demo != demo:
                raise ValueError("Adapter restarted or data sources changed; split this recording")
            if packet.tick_ms > 86_400_000:
                raise ValueError("Stream exceeds the one-day v1 duration limit")
            if packet.kind == STATUS:
                if packet.sequence < produced:
                    raise ValueError("Status sequence moved backwards")
                produced = packet.sequence
                last_status = packet
                continue
            identity = (packet.tick_ms, packet.pid, packet.raw)
            if packet.sequence in seen:
                if seen[packet.sequence] != identity:
                    raise ValueError("Conflicting duplicate sample")
                duplicates += 1
                continue
            if packet.sequence <= last_seq or packet.tick_ms < last_tick:
                raise ValueError("Sample order moved backwards")
            gaps += packet.sequence - last_seq - 1
            last_seq, last_tick = packet.sequence, packet.tick_ms
            produced = max(produced, packet.sequence)
            seen[packet.sequence] = identity
            captured = anchor[0] + timedelta(milliseconds=packet.tick_ms-anchor[1])
            key, unit, value = packet.reading()
            events.append({"timestamp_utc": captured.isoformat(), "updated": captured.timestamp(),
                           "elapsed_mono_s": packet.tick_ms/1000, "channel": key, "unit": unit,
                           "value": value, "raw_hex": packet.raw.hex().upper(), "source": "OBD 01 over BLE",
                           "sequence": packet.sequence, "stream_id": stream,
                           "received_utc": received.isoformat(), "simulated": demo,
                           "timestamp_basis": "adapter clock anchored to first phone status receipt"})
    if not events:
        raise ValueError("No measurements in this recording")
    complete = bool(footer and footer["reason"] == "stopped" and last_status and
                    not last_status.flags & ACTIVE and last_status.sequence == last_seq)
    gaps += max(0, produced-last_seq)
    return {"header": header, "events": events, "demo": demo, "sha256": digest.hexdigest(),
            "complete": complete, "missing": gaps, "duplicates": duplicates,
            "stream": stream, "produced": produced}


@contextmanager
def directory_lock(directory):
    # An OS lock is released on a crash; the small lock file may safely remain.
    with (directory / ".phone-import.lock").open("a+b") as handle:
        handle.seek(0, 2)
        if handle.tell() == 0:
            handle.write(b"0"); handle.flush()
        handle.seek(0)
        if os.name == "nt":
            import msvcrt
            try:
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError:
                raise ValueError("Another phone import is running. Try again when it finishes.") from None
            try:
                yield
            finally:
                handle.seek(0); msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
        else:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                yield
            finally:
                fcntl.flock(handle, fcntl.LOCK_UN)


def import_journal(source, directory, *, allow_demo=False):
    parsed = read_journal(source)
    directory = Path(directory)
    if parsed["demo"] and (not allow_demo or directory.name != "demo-imports"):
        raise ValueError("Simulated data cannot enter your car recordings. Use --demo with a demo-imports folder.")
    directory.mkdir(parents=True, exist_ok=True)
    with directory_lock(directory):
        return publish(parsed, directory)


def publish(parsed, directory):
    # The full journal hash makes exact retries idempotent; an existing different
    # revision of the same phone session is rejected rather than silently duplicated.
    for existing in directory.glob("*.json"):
        try:
            meta = json.loads(existing.read_text(encoding="utf-8"))
        except (ValueError, OSError):
            continue
        mobile = meta.get("context", {}).get("mobile", {})
        if mobile.get("session_id") == parsed["header"]["id"]:
            if mobile.get("sha256") == parsed["sha256"]:
                return {**meta, "already_imported": True}
            raise ValueError("A different revision of this phone session is already imported")
    events = parsed["events"]
    first, last = events[0], events[-1]
    session_id = utc(first["timestamp_utc"]).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:6]
    meta = {"id": session_id, "schema_version": 5, "label": ("DEMO — " if parsed["demo"] else "") + parsed["header"]["label"],
            "vin": "", "started": first["timestamp_utc"], "ended": last["timestamp_utc"],
            "samples": len(events), "observations": len(events),
            "duration": last["elapsed_mono_s"]-first["elapsed_mono_s"],
            "status": "saved" if parsed["complete"] else "interrupted",
            "reason": "Imported phone recording" if parsed["complete"] else "Phone recording interrupted or not fully drained",
            "source": "SIMULATED BLE prototype" if parsed["demo"] else "Macchina A0 / Wattune iPhone BLE",
            "sampling": "One row per newly acquired reading. Hardware elapsed timestamps; UTC is estimated from phone receipt. No forward filling.",
            "units": {"rpm": "rpm", "speed": "km/h"},
            "context": {"vehicle_profile": "jetta-gli", "identity_verified": False,
                        "profile_note": "Phone profile selection; this prototype does not verify VIN or ECU identity.",
                        "mobile": {"session_id": parsed["header"]["id"], "sha256": parsed["sha256"],
                                   "stream_id": parsed["stream"], "simulated": parsed["demo"],
                                   "missing_samples": parsed["missing"], "duplicate_packets": parsed["duplicates"],
                                   "complete": parsed["complete"], "channels": ["rpm", "speed"]}}}
    if parsed["missing"]:
        meta["reason"] += f"; {parsed['missing']} missing samples"
    # Publish metadata last: Wattune cannot list an incomplete import. Temporary
    # files stay on the destination volume for atomic replacements.
    with tempfile.TemporaryDirectory(prefix=".phone-import-", dir=directory) as staging:
        staging = Path(staging)
        with (staging / "raw").open("w", encoding="utf-8", newline="\n") as raw:
            for event in events:
                raw.write(json.dumps(event, allow_nan=False)+"\n")
        with (staging / "csv").open("w", encoding="utf-8", newline="") as handle:
            fields = ["timestamp_utc", "elapsed_s", "updated_channels", "rpm_rpm", "rpm_age_ms", "speed_km_h", "speed_age_ms"]
            writer = csv.DictWriter(handle, fieldnames=fields)
            writer.writeheader()
            for e in events:
                key = e["channel"]
                writer.writerow({"timestamp_utc": e["timestamp_utc"], "elapsed_s": e["elapsed_mono_s"],
                                 "updated_channels": key, "rpm_rpm" if key == "rpm" else "speed_km_h": e["value"], key+"_age_ms": 0})
        (staging / "meta").write_text(json.dumps(meta, indent=2, allow_nan=False), encoding="utf-8")
        published = []
        try:
            for temporary, extension in (("raw", "jsonl"), ("csv", "csv"), ("meta", "json")):
                target = directory / f"{session_id}.{extension}"
                if target.exists():
                    raise ValueError("Recording identifier collision")
                os.replace(staging / temporary, target)
                published.append(target)
        except Exception:
            for target in published:
                target.unlink(missing_ok=True)
            raise
    return meta


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("recording", type=Path)
    parser.add_argument("--destination", type=Path, required=True)
    parser.add_argument("--demo", action="store_true")
    args = parser.parse_args()
    print(json.dumps(import_journal(args.recording, args.destination, allow_demo=args.demo), indent=2))
