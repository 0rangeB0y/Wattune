WATTUNE WIRELESS FOUNDATION — 7 December 2026

This is the first working OFFLINE foundation for an iPhone logger. It does
not yet collect real car data wirelessly. Your existing Wattune Windows app,
USB connection, A0 firmware, real recordings and ECU were not changed.

WHAT IS BUILT
* A versioned Bluetooth packet format with adapter timestamps, stream IDs,
  sequence numbers, explicit simulation markers, and replay acknowledgements.
* Compilable ESP32/A0 BLE demo firmware. It generates simulated RPM and speed;
  it contains no CAN driver, diagnostic requests or ECU write functions.
* An iPhone SwiftUI/CoreBluetooth source project for pairing, starting/stopping,
  local recording, reconnecting, recovering an interrupted journal, and sharing
  saved files. Background Bluetooth and state restoration are configured.
* A native Windows "Import Phone Recording.exe" file picker. It validates
  phone journals and converts them to Wattune's CSV/JSONL/metadata format.
* Offline tests and a deliberately simulated sample drive.

WHAT WAS VERIFIED HERE
23 Python tests pass, including timing, replay, lost samples, malformed data,
concurrent/duplicate imports and compatibility with the existing recording list.
All 68 existing Wattune tests pass.
The BLE firmware compiles for the ESP32 with pinned PlatformIO dependencies.
The compiler also checks the shared packet vector and buffer overflow/ACK rules.
The iPhone source has NOT been compiled or run: that requires Apple's tools.
Pairing, lock-screen behavior, CarPlay interruptions, power draw and achievable
wireless rates remain untested. No firmware was uploaded to your A0.

TRY THE WINDOWS IMPORTER NOW
1. Open "Import Phone Recording.exe" in this folder.
2. Select examples/Simulated-drive.wattune.
3. The importer reports the sample count, missing readings and completion.
   This example deliberately has 2 missing samples and 2 replayed packets.
4. Simulated recordings go only into demo-imports. They cannot enter your real
   car-dashboard/logs folder. Repeating an import does not duplicate it.

Once real wireless collection is implemented, genuine phone recordings will
appear in Wattune > Recordings after import. The importer remembers your
desktop app location in wattune-local.json, which is excluded from Git.
On another computer it asks you to choose the folder containing Wattune.exe.
The wireless project can live independently of the desktop app. No changes
to the installed desktop Wattune EXE are needed.
The initial import is manual file sharing; automatic home Wi-Fi sync is not
implemented. It does not open a network listener or upload logs to a service.

WHEN YOU CAN BORROW A MAC
Copy "Wattune iPhone source.zip" to the Mac and unzip it. Open
ios/Wattune.xcodeproj in a current Xcode compatible with your iPhone's iOS.
The minimum app target is iOS 16. There are no third-party iOS dependencies.
Select the Wattune target > Signing & Capabilities > your Apple team. Use a
unique bundle identifier if Apple requires one. Connect and trust your iPhone,
enable Developer Mode if requested, select the physical phone and build/run.
The project may need fixes identified by its first real Xcode compile.
Do not expect a simulator to validate real Bluetooth or background recording.
Free personal-team provisioning expires after 7 days. Borrowed Mac access
gets us through the initial test; it does not remove renewal requirements.

Optional Mac checks from the ios folder:
  swift test
  xcodebuild -project Wattune.xcodeproj -scheme Wattune \
    -sdk iphonesimulator -configuration Debug CODE_SIGNING_ALLOWED=NO build

NEXT IMPLEMENTATION MILESTONES
1. Compile the iPhone app and fix any Apple SDK/signing issues.
2. Arrange a separate USB-only A0 bench test. Before replacing its firmware,
   preserve the currently working firmware/settings and a verified restore path.
   Installing this demo would replace ESP32RET and temporarily remove the USB
   interface used by desktop Wattune. This has NOT been done.
3. Prove pairing, saved-before-ACK replay, locked-screen capture, force-quit,
   app restoration, phone calls, reconnects and interrupted-file recovery.
4. Port the existing read-only ECU identification and polling into the adapter,
   starting with supported RPM/speed and fixed engine diagnostic addresses.
   Verify the A0 CAN pin/power setup against its hardware before enabling it.
5. Extend the packet schema for the verified VW UDS channels, retaining their
   identity checks, raw data, timing and current interpretation limitations.
6. Validate rates on the parked car and compare with USB logs before drives.
   No ECU flashing or tuning capability is part of this infrastructure.

PRACTICAL LIMITS OF THIS PROTOTYPE
The adapter demo keeps 512 samples in RAM: about 51 seconds at its nominal
10 combined samples/second (5 RPM and 5 speed). These are simulation rates,
not measured vehicle rates. Older samples are dropped on overflow and their
sequence gaps are reported. Power loss loses the adapter's unsaved RAM buffer.
Collection stops after 60 seconds without client contact, or after 24 hours.
The phone commits each packet before acknowledging it. iOS can still terminate
or suspend an app; force-quitting it can prevent automatic restoration.
"Save as interrupted" retains the phone journal and abandons any remaining
adapter buffer for that stream, so another recording can start later.
Journals are limited to 64 MB. Partial final lines are rejected for recovery,
not silently trimmed. Original phone files are never deleted by the importer.
Wall-clock timestamps are estimates anchored to first phone status receipt;
relative sample timing comes from the adapter, not delayed BLE arrival.
These two-channel imports do not automatically become performance baselines
and do not prove vehicle identity or tune safety.

DEVELOPER BUILD NOTES
Run Python tests from the wireless project folder:
  python -m unittest discover -s tests -v
The optional desktop integration test uses the desktop location in
wattune-local.json, or a sibling car-dashboard folder. It is skipped when
that separate source project is unavailable. The other tests are standalone.
Firmware: platformio run --project-dir firmware
No upload target is included in this guide. The build does not touch hardware.
On Windows use a short PlatformIO cache path to avoid long-path extraction
errors. This workspace used Documents/Codex/work/wattune-pio.
Protocol details are in PROTOCOL.txt. Validation details are in validation.json.

The firmware uses the pinned Arduino-ESP32 and ESP32 BLE libraries supplied
by PlatformIO. Their license files remain in the downloaded framework cache;
review redistribution obligations before distributing compiled firmware.
