import csv
from datetime import datetime
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from protocol import Packet, SAMPLE, STATUS, DEMO, ACTIVE, START, ACK, control
from import_recording import import_journal, read_journal, directory_lock
from simulate import demo_journal


class ProtocolTests(unittest.TestCase):
    def test_golden_sample_at_minimum_ble_payload(self):
        packet = Packet(SAMPLE, DEMO, 0x12345678, 1, 100, 0x0C, bytes.fromhex("0fa0"))
        self.assertEqual(packet.encode().hex(), "570101017856341201000000640000000c020fa0")
        self.assertEqual(packet.reading(), ("rpm", "rpm", 1000))
        self.assertEqual(Packet.decode(packet.encode()), packet)

    def test_speed_decoding_and_padding(self):
        packet = Packet(SAMPLE, DEMO, 1, 2, 100, 0x0D, b"\x64")
        self.assertEqual(packet.reading(), ("speed", "km/h", 100))
        corrupt = bytearray(packet.encode()); corrupt[-1] = 1
        with self.assertRaises(ValueError): Packet.decode(corrupt)

    def test_malformed_packets_rejected(self):
        good = Packet(SAMPLE, DEMO, 1, 1, 100, 0x0C, b"\x01\x02").encode()
        variants = [good[:-1], good+b"\x00"]
        for offset, value in [(0, 0), (1, 2), (2, 3), (3, 5), (16, 0x22), (17, 1), (4, 0), (8, 0)]:
            bad = bytearray(good); bad[offset] = value; variants.append(bad)
        for data in variants:
            with self.subTest(data=data), self.assertRaises(ValueError): Packet.decode(data)

    def test_control_has_fixed_operations_and_stream(self):
        self.assertEqual(control(START, 0x12345678).hex(), "01017856341200000000")
        self.assertEqual(len(control(ACK, 1, 2)), 10)
        for op in (0, 6, 0x27, 0x2E, 0x34):
            with self.assertRaises(ValueError): control(op, 1)
        with self.assertRaises(ValueError): control(START)


class JournalTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.source = self.root / "phone.wattune"
        self.rows = demo_journal(self.source, count=20, reconnect_at=12)

    def tearDown(self): self.temporary.cleanup()

    def save(self, rows=None):
        self.source.write_text("".join(json.dumps(r)+"\n" for r in (rows or self.rows)), encoding="utf-8")

    def change_packet(self, index, **kwargs):
        packet = Packet.decode(bytes.fromhex(self.rows[index]["packet_hex"]))
        self.rows[index]["packet_hex"] = Packet(**(packet.__dict__ | kwargs)).encode().hex()
        self.save()

    def test_reconnect_preserves_adapter_timing(self):
        result = read_journal(self.source)
        self.assertTrue(result["complete"])
        self.assertEqual(len(result["events"]), 20)
        first = result["events"][0]
        self.assertEqual(first["elapsed_mono_s"], .1)
        self.assertEqual(first["timestamp_utc"], "2026-12-07T17:00:00.100000+00:00")
        last = result["events"][-1]
        self.assertEqual(last["elapsed_mono_s"], 2)
        self.assertGreater(datetime.fromisoformat(last["received_utc"]), datetime.fromisoformat(last["timestamp_utc"]))

    def test_missing_and_replayed_samples_counted(self):
        demo_journal(self.source, count=20, drop=(3, 4), duplicate=(7, 10), reconnect_at=12)
        result = read_journal(self.source)
        self.assertEqual((result["missing"], result["duplicates"], len(result["events"])), (2, 2, 18))

    def test_conflicting_duplicate_rejected(self):
        self.rows.insert(3, dict(self.rows[2])); self.change_packet(3, raw=b"\x00\x00")
        with self.assertRaisesRegex(ValueError, "Conflicting"): read_journal(self.source)

    def test_out_of_order_rejected(self):
        self.rows[3], self.rows[4] = self.rows[4], self.rows[3]; self.save()
        with self.assertRaisesRegex(ValueError, "order"): read_journal(self.source)

    def test_adapter_restart_rejected(self):
        self.change_packet(4, stream=99)
        with self.assertRaisesRegex(ValueError, "restarted"): read_journal(self.source)

    def test_mixed_simulation_rejected(self):
        self.change_packet(4, flags=0)
        with self.assertRaisesRegex(ValueError, "sources changed"): read_journal(self.source)

    def test_footer_without_drained_buffer_is_interrupted(self):
        self.rows.pop(-3); self.save()
        result = read_journal(self.source)
        self.assertFalse(result["complete"]); self.assertEqual(result["missing"], 1)

    def test_missing_footer_recovers_as_interrupted(self):
        self.rows.pop(); self.save()
        self.assertFalse(read_journal(self.source)["complete"])

    def test_truncated_tail_preserved_not_imported(self):
        with self.source.open("ab") as f: f.write(b'{"type":')
        before = self.source.read_bytes()
        with self.assertRaisesRegex(ValueError, "Incomplete"): read_journal(self.source)
        self.assertEqual(self.source.read_bytes(), before)

    def test_requires_status_anchor(self):
        self.rows.pop(1); self.save()
        with self.assertRaisesRegex(ValueError, "status timestamp"): read_journal(self.source)

    def test_requires_timezone(self):
        self.rows[1]["received_utc"] = "2026-12-07T17:00:00"; self.save()
        with self.assertRaisesRegex(ValueError, "timezone"): read_journal(self.source)

    def test_unknown_vehicle_and_packet_injection_rejected(self):
        self.rows[0]["vehicle_profile"] = "../../outside"; self.save()
        with self.assertRaisesRegex(ValueError, "vehicle profile"): read_journal(self.source)

    def test_extra_content_after_footer_rejected(self):
        self.rows.append(self.rows[2]); self.save()
        with self.assertRaisesRegex(ValueError, "after recording end"): read_journal(self.source)

    def test_simulated_data_never_enters_real_library(self):
        for allow in (False, True):
            with self.assertRaisesRegex(ValueError, "Simulated"):
                import_journal(self.source, self.root/"logs", allow_demo=allow)
        self.assertFalse((self.root/"logs").exists())

    def test_import_is_idempotent_and_does_not_fill_missing_channels(self):
        destination = self.root/"demo-imports"
        first = import_journal(self.source, destination, allow_demo=True)
        second = import_journal(self.source, destination, allow_demo=True)
        self.assertEqual(first["id"], second["id"])
        self.assertTrue(second["already_imported"])
        self.assertEqual(len(list(destination.glob("*.json"))), 1)
        with (destination/(first["id"]+".csv")).open(newline="", encoding="utf-8") as file:
            rows = list(csv.DictReader(file))
        self.assertEqual(len(rows), 20)
        self.assertEqual(rows[0]["speed_km_h"], "")
        self.assertEqual(rows[1]["rpm_rpm"], "")
        self.assertFalse(first["context"]["identity_verified"])
        self.assertNotIn("performance", first["context"])

    def test_changed_revision_is_not_silently_duplicated(self):
        destination = self.root/"demo-imports"
        import_journal(self.source, destination, allow_demo=True)
        self.rows[0]["label"] = "Different title"; self.save()
        with self.assertRaisesRegex(ValueError, "different revision"):
            import_journal(self.source, destination, allow_demo=True)

    def test_no_sample_file_rejected(self):
        self.save([self.rows[0], self.rows[1], self.rows[-1]])
        with self.assertRaisesRegex(ValueError, "No measurements"): read_journal(self.source)

    def test_concurrent_import_rejected_without_partial_files(self):
        destination = self.root/"demo-imports"; destination.mkdir()
        with directory_lock(destination):
            with self.assertRaises((ValueError, BlockingIOError)):
                import_journal(self.source, destination, allow_demo=True)
        self.assertEqual(list(destination.glob("*.json")), [])
        self.assertEqual(import_journal(self.source, destination, allow_demo=True)["observations"], 20)

    def test_imported_files_load_in_existing_wattune_library(self):
        from desktop_import import desktop_directory
        desktop = desktop_directory(Path(__file__).resolve().parents[1])
        if desktop is None or not (desktop / "recordings.py").is_file():
            self.skipTest("Optional integration test requires the separate desktop Wattune source")
        sys.path.insert(0, str(desktop))
        from recordings import Recordings
        destination = self.root/"demo-imports"
        metadata = import_journal(self.source, destination, allow_demo=True)
        store = Recordings(destination)
        listed = store.list("jetta-gli")
        self.assertEqual(len(listed), 1)
        self.assertEqual(listed[0]["id"], metadata["id"])
        self.assertTrue(listed[0]["raw_available"])
        self.assertEqual(store.list("golf-r"), [])
        self.assertTrue(store.file_path(metadata["id"], "csv").is_file())


if __name__ == "__main__": unittest.main()
