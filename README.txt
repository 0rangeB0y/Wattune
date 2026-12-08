WATTUNE USB + BLUETOOTH — 7 December 2026

ONE ADAPTER FIRMWARE
The a0-combined build provides the existing Wattune desktop USB transport
and encrypted iPhone Bluetooth logging in one image. No firmware switching
is needed between these two Wattune clients. This is a dedicated read-only
logger, not a general ESP32RET/GVRET adapter or ECU flashing tool.

PHONE: initial real-car channels are standard OBD RPM and vehicle speed.
DESKTOP: the existing approved OBD, VW UDS and Mode 06 requests remain
supported, including groups of up to eight UDS measurement identifiers.
The existing desktop VIN/ECU identity checks remain in the desktop software.
Phone readings are generic OBD; the phone does not independently verify VIN.
Its GLI profile label must not be mistaken for verified ECU identification.

One gateway owns the physical ECU conversation at a time. USB has priority.
The phone shares USB RPM/speed replies when available and polls in gaps.
Phone-only polling targets one request per 100 ms, alternating RPM/speed
(approximately 5 Hz each if the ECU responds). This is a target, not a
measured vehicle rate. Simultaneous desktop activity can change phone rates.
Each sample is marked with ECU-response time, not Bluetooth arrival time.
There is no fake reading or zero substitution when the ECU does not reply.

The firmware accepts only the documented read allowlist. It blocks other
CAN addresses, diagnostic writes, session changes, unlocking, coding,
clearing faults, routines and flashing. Multi-frame USB requests are fully
assembled and checked before any part reaches the car. Both ISO-TP sides
respect flow control, sequence order, bounds and timeouts. Disconnected
ECU reads time out; bus-off requires a power cycle rather than automatic
unbounded retries. No reads start just because the adapter receives power:
start a phone recording or connect/start the desktop logger explicitly.

BUILD
Use PlatformIO: pio run -d firmware -e a0-combined
Pinned Espressif32 6.10.0, Arduino 2.0.17, ESP32 board without PSRAM.
A0 CAN: RX4, TX5, enable pins13/21 low, 500 kbit/s, 7E0/7E8.
USB: 1,000,000 baud, Wattune LAWICEL transmit / GVRET text receive subset.
The local USB command WATTUNE? reports mode and counters without querying
or changing the vehicle. Arbitrary adapter configuration is unsupported.

BENCH BUILD
pio run -d firmware -e a0-bench
This image does not initialize CAN. It runs transport/gateway assertions
on the ESP32, then supplies a simulated ECU for desktop integration tests.
Its BLE readings are always marked simulation. It is never a car-test image.
Builds do not automatically upload. Keep the verified original 16 MB device
backup private; it can contain saved wireless settings. Restoration by
writing that backup has not been tested.

IPHONE UPDATE
On the Mac, pull this repository and reopen ios/Wattune.xcodeproj. Select
your iPhone and personal team, then Run. Updated labels distinguish real
car readings from simulation. The updated Swift UI still needs an Xcode
build on your Mac; Windows cannot perform that verification.
Keep the current pairing: the adapter retains its saved passkey and bonds.
It may still display the old cached device name briefly; the service UUID
is unchanged. No need to pair through iPhone Settings before opening Wattune.

FIRST CAR TEST
After the adapter is installed and the phone app is updated:
1. Park, ignition on, engine off. Connect A0 to the car. USB can remain
   connected for comparison with the desktop; Bluetooth does not require it.
2. Start a short phone recording. Expect real RPM=0 and speed=0, with samples
   increasing. No readings means check the connection/ignition, not success.
3. If that passes, test at idle outdoors, parking brake set, without revving.
   Compare phone RPM with the desktop, stop/save, and inspect both logs.
4. Test 5–10 minutes with the screen locked before a normal drive. Do not
   operate the phone or laptop while driving. No performance run is needed.
Real-car operation, simultaneous live USB/BLE rates, and long locked-screen
recording remain unvalidated until those tests are completed.

RECORDINGS AND LIMITS
Use Share in the iPhone app, transfer the .wattune file to Windows, and open
Import Phone Recording.exe. Real files go into the existing desktop history;
simulated files are isolated in demo-imports. Importing the same file twice
is safe. Sync is manual; no automatic cloud or home Wi-Fi upload exists.
512 samples are buffered in adapter RAM. Overflow is reported through
sequence gaps. Power loss loses unsent RAM readings. Collection stops after
60 seconds without phone contact, or 24 hours per stream. The phone commits
each packet before ACK. iOS can still suspend/terminate an app; force-quitting
can prevent restoration. Journals are limited to 64 MB. Empty recordings
contain no vehicle data and cannot be imported as drives.
