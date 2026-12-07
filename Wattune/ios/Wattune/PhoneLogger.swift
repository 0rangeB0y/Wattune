import Foundation
import CoreBluetooth
import Combine

final class PhoneLogger: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var message = "Bluetooth logger prototype. No car measurements yet."
    @Published var devices = [CBPeripheral]()
    @Published var ready = false
    @Published var recording = false
    @Published var stopping = false
    @Published var simulated = true
    @Published var rpm: Double?
    @Published var speed: Double?
    @Published var samples = 0
    @Published var missing: UInt32 = 0
    @Published var files = [URL]()
    @Published var lastReading: Date?
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var controlCharacteristic: CBCharacteristic?
    private var journal: PhoneJournal?
    private var wantConnection = false
    private var adapterActive = false
    private let service = CBUUID(string: BLEPacket.service)

    override init() {
        super.init()
        do {
            journal = try PhoneJournal.recover(); recording = journal != nil
            samples = journal?.count ?? 0; missing = journal?.missing ?? 0
            if recording { message = "Recovered the local recording. Reconnect to resume." }
        } catch { message = error.localizedDescription }
        refreshFiles()
        central = CBCentralManager(delegate: self, queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "Wattune.BLE.central.v1"])
    }
    func refreshFiles() { files = PhoneJournal.files().filter { $0.lastPathComponent != "Active.wattune" } }
    func scan() {
        guard central.state == .poweredOn else { message = "Enable Bluetooth in Settings."; return }
        devices = []; message = "Looking for the Wattune prototype adapter…"
        central.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }
    func connect(_ device: CBPeripheral) {
        central.stopScan(); wantConnection = true; peripheral = device; device.delegate = self
        UserDefaults.standard.set(device.identifier.uuidString, forKey: "Wattune.adapter")
        message = "Connecting. Pair using the code printed by the adapter over USB."
        central.connect(device, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
    }
    func start(label: String) {
        guard ready, journal == nil, !adapterActive else { message = "Connect an idle adapter before starting."; return }
        do {
            let stream = UInt32.random(in: 1...UInt32.max)
            journal = try PhoneJournal(label: label, stream: stream)
            recording = true; stopping = false; samples = 0; missing = 0; rpm = nil; speed = nil; lastReading = nil
            send(1, stream: stream); message = "Starting the adapter stream…"
        } catch { message = error.localizedDescription }
    }
    func stop() {
        guard let journal = journal else { return }
        stopping = true
        if ready {
            send(2, stream: journal.stream)
            message = "Stopping and saving buffered readings…"
        } else {
            message = "Disconnected. Reconnect to collect the buffer, or save as interrupted."
        }
    }
    func saveInterrupted() {
        if ready, let journal = journal { send(2, stream: journal.stream) }
        finish(interrupted: true)
    }
    private func finish(interrupted: Bool) {
        guard let journal = journal else { return }
        do {
            _ = try journal.finish(interrupted: interrupted)
            if interrupted {
                // Persist cleanup so a disconnected adapter can be reused later.
                // A previous stream identifier cannot clear a different stream.
                UserDefaults.standard.set(NSNumber(value: journal.stream), forKey: "Wattune.abandonedStream")
                send(5, stream: journal.stream)
            }
            self.journal = nil; recording = false; stopping = false; refreshFiles()
            message = interrupted ? "Saved as interrupted. Missing data has not been filled in." : "Saved on your iPhone. Share the file to your laptop when convenient."
        } catch { message = "Could not finish saving: \(error.localizedDescription)" }
    }
    private func send(_ op: UInt8, stream: UInt32, sequence: UInt32 = 0) {
        guard let peripheral = peripheral, let characteristic = controlCharacteristic, ready else { return }
        peripheral.writeValue(BLEPacket.command(op, stream: stream, sequence: sequence), for: characteristic, type: .withResponse)
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            ready = false
            message = central.state == .unauthorized ? "Allow Bluetooth access in Settings." : "Bluetooth is unavailable. Any saved phone readings remain on disk."
            return
        }
        if journal != nil, peripheral == nil, let value = UserDefaults.standard.string(forKey: "Wattune.adapter"),
           let id = UUID(uuidString: value), let saved = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(saved)
        }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard journal != nil, let savedID = UserDefaults.standard.string(forKey: "Wattune.adapter"),
              let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first(where: { $0.identifier.uuidString == savedID }) else { return }
        peripheral = restored; restored.delegate = self; wantConnection = true
        if restored.state == .connected { restored.discoverServices([service]) }
    }
    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if !devices.contains(where: { $0.identifier == device.identifier }) { devices.append(device) }
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self; peripheral.discoverServices([service])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        ready = false; message = error?.localizedDescription ?? "Connection failed. Tap the adapter to retry."
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        ready = false; controlCharacteristic = nil; lastReading = nil
        message = "Connection lost. Local readings are saved; trying to reconnect."
        if wantConnection && journal != nil { central.connect(peripheral) }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error { message = error.localizedDescription; return }
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else { message = "Wattune BLE service is missing."; return }
        peripheral.discoverCharacteristics([CBUUID(string: BLEPacket.data), CBUUID(string: BLEPacket.control)], for: found)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error { message = error.localizedDescription; return }
        controlCharacteristic = service.characteristics?.first { $0.uuid == CBUUID(string: BLEPacket.control) }
        guard controlCharacteristic != nil, let data = service.characteristics?.first(where: { $0.uuid == CBUUID(string: BLEPacket.data) }) else {
            message = "The adapter is missing the required Bluetooth characteristics."; return
        }
        peripheral.setNotifyValue(true, for: data)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error { message = "Pairing or subscription failed: \(error.localizedDescription)"; return }
        ready = characteristic.isNotifying && controlCharacteristic != nil
        guard ready else { return }
        message = "Connected. Waiting for adapter status…"
        if let abandoned = UserDefaults.standard.object(forKey: "Wattune.abandonedStream") as? NSNumber {
            send(5, stream: abandoned.uint32Value)
        }
        if let journal = journal {
            send(3, stream: journal.stream)
            if stopping { send(2, stream: journal.stream) }
        } else { send(3, stream: 0) }
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error { message = "Bluetooth command failed: \(error.localizedDescription). The journal is preserved." }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error { message = error.localizedDescription; return }
        guard characteristic.uuid == CBUUID(string: BLEPacket.data), let bytes = characteristic.value else { return }
        do {
            let packet = try BLEPacket(bytes)
            simulated = packet.demo
            if packet.kind == 2 { adapterActive = packet.active }
            guard let journal = journal else {
                if packet.kind == 2 { message = packet.active ? "Adapter has an existing stream. Recover its recording before starting another." : "Adapter ready. This firmware produces simulated RPM and speed only." }
                return
            }
            // Ignore a status already queued before START. The requested stream
            // identifier prevents old data being assigned to a new phone session.
            if journal.lastStatus == nil && packet.stream != journal.stream { return }
            let added = try journal.accept(packet)
            if packet.kind == 1 {
                // accept() writes and synchronizes before this ACK; a lost ACK is
                // safe because the same sequence is deduplicated after reconnect.
                send(4, stream: packet.stream, sequence: packet.sequence)
                if added {
                    if packet.pid == 0x0C { rpm = packet.value } else { speed = packet.value }
                    samples = journal.count; missing = journal.missing; lastReading = Date()
                    message = "\(packet.demo ? "SIMULATION — " : "")Recording locally. \(missing) missing samples detected."
                }
            }
            if journal.drained { finish(interrupted: !stopping) }
        } catch {
            message = "Recording paused: \(error.localizedDescription)"
            if let journal = journal { send(2, stream: journal.stream) }
            // No ACK: a sample that could not be saved remains in the bounded
            // adapter buffer. User can reconnect or export the interrupted log.
        }
    }
}
