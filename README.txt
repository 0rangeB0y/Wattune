A0 BLUETOOTH STATUS LED
Slow dim blue blink: powered, waiting for a secure phone connection.
Steady dim green: current Bluetooth connection is authenticated.
Blue timing: 0.7 seconds on, 1.3 seconds off. The timing is nonblocking;
CAN/BLE processing continues normally, and LED writes occur only when the
color changes. Stored pairing keys are unchanged. No iPhone rebuild needed.

WATTUNE 0.3.3 - ORDERED LOSSLESS BIT PACKING
Readings use stable channel-slot order and a hierarchical presence bitmap.
There are 128 reserved measurement slots. No per-reading channel ID is sent
in envelope v4. Definitions for new slots must still be added on both ends.
Acquisition sequence offsets preserve the original order when channel order
is different; the logger does not sort away timing or conceal missing data.

Timestamp offsets use the number of bits the frame actually needs. Raw value
bits use the smallest per-frame choice: original widths, leading-zero removal
by native width, or frame-of-reference bases plus packed differences. Signed
and floating-point representations retain their exact original bit patterns.
Frames remain independent, so loss of one frame cannot poison later decoding.

Measured OFFLINE with at most 20 ms grouping and 16 readings per frame:
- Casual drive: 56,032 eligible readings / 52 channels; payload 1,120,640 ->
  379,854 bytes (66.10% reduction from original; 16.52% beyond v3 packing).
- Uploaded simulation: 6,905 retained readings / 62 channels; 138,100 ->
  42,904 bytes (68.93% reduction from original; 27.13% beyond v3 packing).
496 drive rows without matching raw-byte payloads were excluded. Missing
readings in the uploaded simulation cannot be reconstructed by compression.
These are replay payload sizes, not a live Bluetooth throughput guarantee.

Python reference: ordered_codec.py. Tests: tests/test_ordered_codec.py.
Shared Python/ESP32/Swift fixtures: generate_ordered_vectors.py.
Benchmark: benchmark_compression.py; optional libraries lz4, zstandard,
heatshrink2 are for offline comparison only, not adapter/app dependencies.
The iPhone still requires a Mac/Xcode build; new Swift tests are unexecuted
on this Windows host. Pull, build/run, then repeat the USB-only 200/s test.

WATTUNE 0.3.2 - LOSSLESS BLUETOOTH PACKING AND BOUNDED COMMANDS
The A0 can now group up to 16 readings into one independent compact frame.
Repeated stream/sequence/time fields are shared; millisecond time deltas and
original raw measurement bytes are retained exactly. The phone expands each
frame back to existing 20-byte v2 journal packets. Importers need no upgrade.
The app explicitly opts in after each secured connection. Old apps continue
receiving individual v2 packets; low negotiated MTU also uses that fallback.

There is at most one Bluetooth write-with-response outstanding. Waiting
cumulative ACKs coalesce to the newest durable sequence, STOP has priority,
and the last ACK of a completed stream precedes starting another stream.
The unchanged 2048-reading buffer and fixed-rate simulations still expose
any overload. No sampling-rate reduction is presented as a throughput fix.

The 62-channel payload is 1240 bytes as individual readings, 554 bytes with
four-reading groups, or 362 bytes with sixteen-reading groups (before BLE
overhead). These are calculated encoding sizes, not measured phone throughput.

On the Mac: git pull, then run the Wattune scheme on the connected iPhone in
Xcode. Pure protocol/queue tests can be run with `cd ios` then `swift test`.
Retest USB-only simulation at 200 readings/sec for 45 seconds. Stop/save and
let Drive upload. Verify zero missing readings, a bounded buffer, prompt
stopping, and the compact-frame metrics before moving to the parked car.
The iPhone build and new Swift tests have not yet run on this Windows host.

WATTUNE 0.3.1 — ADAPTER HANDSHAKE AND STOP RECOVERY
The A0 control characteristic still requires encrypted MITM-protected writes.
A successful write that passed that GATT permission now confirms the current
secured connection instead of being discarded by a stale application flag.
USB WATTUNE? includes Bluetooth/authentication/subscription/command counters.
The A0 LED blinks dim blue while waiting for a secure Bluetooth connection,
then stays dim green when that connection is established. Neither color
confirms ECU communication or recording. A saved pairing alone is not a connection.

The iPhone waits for an actual status packet before enabling Record. It labels
an unconfirmed connection as awaiting status, not simulation. Missing status
or unconfirmed recording commands are reported explicitly. After 15 seconds
without completing a stop, Retry stop and Save as interrupted remain available.
Saving as interrupted can omit readings still in the adapter's RAM buffer.
Update the iPhone from Xcode after pulling this repository. New Swift recovery
tests are included; they still need execution on a Mac. The adapter application
was installed and its phone handshake verified with the car unplugged.
Real-car collection remains unverified after this correction.
GOOGLE DRIVE FLOW — VERSION 0.3
Automatic uploads and Windows imports are available after one-time setup.
See GOOGLE_DRIVE_SETUP.txt for the configured account and setup details.
This update adds GoogleSignIn-iOS 10.1.0 through Swift Package Manager.
Build/run in Xcode and validate a simulated upload before using it for car logs.

WATTUNE 0.2 — ALL-CHANNEL PHONE LOGGER

One A0 firmware supports both the existing desktop USB connection and iPhone
Bluetooth. The phone now defines the same 61 direct measurements as the
desktop, plus estimated air mass per cylinder event: 62 definitions total.
Defined does not mean available: unsupported/declined channels stay blank.
Unverified values keep their warnings in the phone view and imported logs.
The A0 remains a read-only telemetry adapter; no ECU programming was added.

COLLECTION
Standard OBD support masks determine which standard channels are requested.
VW reads require matching 5G0906259Q / 0007 / 06K907425J /
EV_ECM20TFS0205G0906259Q. This verifies an ECU software fingerprint, not VIN.
Mismatch or missing identity disables autonomous VW and Mode 06 collection.
Mode 06 support is checked, and exact record lengths, MID, TID uniqueness
and unit 24 are validated. These are cycle results, not live misfire events.
USB retains the desktop's existing identity checks and read-only allowlist.

One gateway handles ECU conversations. USB requests have priority; the phone
can reuse compatible USB responses. The phone schedules RPM/speed at a 50 ms
requested interval, critical VW groups at 100 ms, other channels more slowly,
and cylinder monitor results at 10 s. These are targets, not measured rates.
Grouped VW reads fall back from eight to three to one identifier on failure.
Unsupported reads are disabled for that recording; other failures back off.
No ECU values are fabricated when a response is missing. The derived air-mass
estimate requires fresh airflow and RPM and retains its estimated label.

THROUGHPUT
BLE v2 still uses 20-byte notifications, even at minimum ATT MTU 23. Up to
64 readings can be in flight. The phone appends small journal batches,
flushes them to disk, then cumulatively acknowledges saved readings. It
limits UI refreshes and retains a bounded replay cache. Recovery reads the
journal incrementally instead of loading every line into memory at once.
The adapter has a 2048-reading RAM buffer. Real phone polling pauses above
1536 queued readings while the phone catches up; simultaneous USB reads can
still add readings. Buffer overflow produces visible sequence gaps. Adapter
power loss loses unsent RAM readings. No unlimited buffering is promised.
Collection stops after 60 s without contact or after 24 h. The phone displays
received/acquired readings per second, buffer use, missing readings, channel
age, latest acquisition interval, save time and read failures/retries.

BUILT-IN SIMULATION TEST — NO FIRMWARE SWITCH NEEDED
Keep A0 connected only by USB to the laptop for the first test.
On the updated iPhone app, select 200 combined readings/second and tap
Test Bluetooth throughput. All 62 channels receive clearly simulated data.
Stop/save after two minutes, then try 400/second with the screen locked for
five minutes. Export both .wattune files for analysis. These are requested
simulation rates, not a claim that the iPhone has sustained them yet.
This mode generates no phone-initiated vehicle requests. An independently
running desktop client can still issue its own authorized reads.
Simulation recordings are marked in every packet and import only into the
separate demo-imports directory, never the car's real drive history.
Look for all 62 channels, no missing samples, stable buffer occupancy and
receipt rates near the selected rate. A rising buffer, acquisition pause or
missing readings means the selected rate needs further work. A short pass
does not establish long background/CarPlay reliability.

UPDATE ON MAC
Pull this repository. Open ios/Wattune.xcodeproj, select your iPhone and
personal signing team, then Run. The new firmware requires this v2 app.
The expanded Swift source and new Swift tests still need Xcode verification
on your Mac; Windows cannot build the iOS app. Pure protocol tests can be run
with swift test in ios. Existing v1 recordings remain readable/importable.
Finish or save any older active recording as interrupted before starting v2.
The BLE service and saved pairing code are unchanged.

WINDOWS
Use the updated Import Phone Recording.exe in C:\Wattune. It now preserves
all supported channels, source labels and interpretation warnings in normal
Wattune CSV/JSONL/metadata files. Google Drive uploads and automatic Windows imports are optional; manual sharing remains available.
A recording has a 64 MB limit shown in the app: save/start another recording
before that limit. At the synthetic test's file density this is roughly
22 minutes at 400 readings/s; actual journal size varies. Automatic recording
rotation is not implemented. A small tail is reserved for interrupted saves.

VERIFICATION AND LIMITS
Both firmware images compile. The CAN-disabled bench runs 482 on-device
assertions, including all-channel acquisition, wrong-ECU rejection, grouped
read fallback, malformed replies, buffer overflow and cumulative ACKs.
Existing desktop USB reads pass against the simulated ECU. 30 Python tests
pass, including old-file compatibility and all-channel import. A generated
120000-reading file (five simulated minutes at 400/s) validates all channels
without missing/duplicate readings. This is NOT an iPhone/Bluetooth benchmark.
No new real-car validation or physical-sensor calibration was performed.
Actual throughput, iOS background behavior and real measurement accuracy
remain to be tested. New protection/intervention flags were not guessed.

BUILD
pio run -d firmware -e a0-combined
pio run -d firmware -e a0-bench
Pinned espressif32 6.10.0 / Arduino 2.0.17, no PSRAM. USB 1000000 baud.
A0 CAN RX4/TX5, enable pins13/21 low, 500 kbit/s, ECU 7E0/7E8 only.
Bench image never initializes CAN. Build does not automatically upload.
Keep the original private 16 MB device backup; restoration by writing it has
not been tested. WATTUNE? is a local status command and makes no car request.

Bluetooth throughput recovery (2026-12-07)
The first 200/s USB-only iPhone stress test received 6328 of 9031 generated
readings across all 62 channels, with 2703 missing (29.93%). Stop, save and
automatic Drive import worked; this was NOT a lossless throughput pass.
The adapter now requests 15-30 ms connection events with zero slave latency,
pipelines up to 32 readings, and advances its send position only after BLE
stack acceptance. Samples are still retained until durable phone ACKs.
WATTUNE? reports negotiated timing and accepted/failed notification counts.
The 20-byte wire v2 protocol and existing iPhone ACK batching are unchanged.
The 200/s and 400/s simulation still run at their selected rate: no hidden
rate reduction or enlarged recording buffer masks a slow link. Retesting
on the phone is required; the scheduler bench test cannot prove radio speed.
