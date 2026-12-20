import Foundation
import CoreBluetooth
import Combine
import UIKit

struct LiveMeasurement {
    let value: Double
    let received: Date
    let tick: UInt32
    let interval: Double?
}

final class PhoneLogger: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var faultSupported = false
    @Published var faultScanning = false
    @Published var faultProgress = 0.0
    @Published var faultMessage = "Connect the adapter, then scan without choosing a warning light."
    @Published var faultReport = FaultReport.saved()
    @Published var faultReportDate = (try? FileManager.default.attributesOfItem(atPath: FaultReport.savedURL.path)[.modificationDate]) as? Date
    private let faultUUID = CBUUID(string: "7bc01003-96ce-4cce-a5a0-8d567b11e001")
    private var faultCharacteristic: CBCharacteristic?
    private var faultRun: UInt32 = 0
    private var faultKind = 0
    private var faultBytes = Data()
    private var faultLength = 0
    private var faultBusy = false
    private var faultDeadline = 0.0
    private var faultTimeout: DispatchWorkItem?

    private func faultFail(_ text: String) {
        faultTimeout?.cancel(); faultTimeout = nil; faultBusy = false; faultScanning = false; faultMessage = text
    }
    private func faultWord(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }
    private func faultReadWord(_ bytes: [UInt8], _ index: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[index + $1]) << ($1 * 8) }
    }
    func startFaultScan() {
        guard ready, faultSupported, !recording, !stopping, !rolloverPending, !adapterActive, buffered == 0, !faultScanning else {
            faultMessage = "Connect the adapter and finish saving any recording before scanning."; return
        }
        guard !checkingVIN else { return }
        faultMessage = "Checking the vehicle VIN…"
        checkVIN(.scan)
    }
    private func beginFaultScan(run: UInt32) {
        faultRun = run; faultBytes = Data(); faultLength = 0
        faultScanning = true; faultProgress = 0; faultDeadline = ProcessInfo.processInfo.systemUptime + 180
        faultMessage = "Checking parked/engine-off conditions, then scanning modules…"
        faultWrite([1] + faultWord(faultRun), kind: 1)
    }
    private func faultWrite(_ bytes: [UInt8], kind: Int) {
        guard faultScanning, !faultBusy, let peripheral = peripheral, let characteristic = faultCharacteristic else { return }
        guard ProcessInfo.processInfo.systemUptime < faultDeadline else { faultFail("Scan timed out; last saved report is unchanged."); return }
        faultBusy = true; faultKind = kind
        let timeout = DispatchWorkItem { [weak self] in self?.faultFail("Fault-scan connection stalled. Reconnect; previous results are preserved.") }
        faultTimeout?.cancel(); faultTimeout = timeout; DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        peripheral.writeValue(Data(bytes), for: characteristic, type: .withResponse)
    }
    private func faultPoll() {
        let run = faultRun
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self = self, self.faultScanning, self.faultRun == run else { return }
            self.faultWrite([0], kind: 0)
        }
    }
    private func faultReceive(_ data: Data) {
        guard faultScanning, faultBusy else { return }
        faultTimeout?.cancel(); faultTimeout = nil; faultBusy = false
        let b = [UInt8](data)
        guard b.first == 1 else { faultFail("Adapter rejected the fault-report request."); return }
        if faultKind == 1 {
            guard b.count == 2, b[1] == 1 else { faultFail("Adapter is busy. Finish the recording and retry."); return }
            faultPoll(); return
        }
        if faultKind == 0 {
            guard b.count == 14 else { faultFail("Invalid fault-scan status."); return }
            let run = faultReadWord(b, 2)
            if run != faultRun { faultPoll(); return }
            let completed = Int(b[6]) | Int(b[7]) << 8
            let total = Int(b[8]) | Int(b[9]) << 8
            faultProgress = total > 0 ? min(1, Double(completed) / Double(total)) : 0
            if b[1] == 5 { faultFail("Adapter busy; no scan was started."); return }
            if b[1] == 2 { faultMessage = "Scanning modules: \(completed)/\(total) checks"; faultPoll(); return }
            guard b[1] == 3 || b[1] == 4 else { faultPoll(); return }
            faultLength = Int(faultReadWord(b, 10))
            guard faultLength > 0 && faultLength <= 24576 else { faultFail("Invalid report size."); return }
            faultBytes = Data(); faultWrite([2] + faultWord(0) + faultWord(faultRun), kind: 2); return
        }
        guard b.count > 10, b.count <= 170, faultReadWord(b, 2) == faultRun,
              Int(faultReadWord(b, 6)) == faultBytes.count, faultBytes.count + b.count - 10 <= faultLength else {
            faultFail("Incomplete or changed report; results were not accepted."); return
        }
        faultBytes.append(contentsOf: b.dropFirst(10))
        if faultBytes.count < faultLength {
            faultWrite([2] + faultWord(UInt32(faultBytes.count)) + faultWord(faultRun), kind: 2); return
        }
        do {
            let report = try FaultReport.validated(faultBytes)
            try faultBytes.write(to: FaultReport.savedURL, options: .atomic)
            faultReport = report; faultReportDate = Date(); faultScanning = false
            faultMessage = report.finished ? "Saved scan. Read \(report.readModules) of 27 candidate modules; review unread modules below." : "Scan stopped: parked/engine-off or ECU identity checks failed. Partial report saved."
        } catch { faultFail("Could not save fault report: " + error.localizedDescription) }
    }
    @Published var message = "Connect the Wattune adapter to record all supported measurements."
    @Published var devices = [CBPeripheral]()
    @Published var connectionStatus = "Bluetooth disconnected"
    @Published var ready = false
    @Published var recording = false
    @Published var stopping = false
    @Published var simulated = false
    @Published var adapterStatusConfirmed = false
    @Published var stopTimedOut = false
    @Published var samples = 0
    @Published var missing: UInt32 = 0
    @Published var continuity = AcquisitionContinuity()
    private var retryCount = 0
    private let stopKey = "Wattune.stopIntent"
    var speedStale: Bool {
        guard recording, ready, !simulated, !stopping, adapterActive, samples > 0 else { return false }
        if let speed = readings[2] { return age(of: speed) > 1 }
        return adapterClockTick > 2000
    }
    var warmingUp: Bool {
        guard recording, ready, !simulated, let rpm = readings[1], age(of: rpm) <= 1, rpm.value >= 500 else { return false }
        return [UInt8(49), 6].contains { id in
            guard let reading = readings[id], age(of: reading) <= (id == 49 ? 15 : 6) else { return false }
            return reading.value < 80
        }
    }
    @Published var files = [URL]()
    @Published var readings = [UInt8: LiveMeasurement]()
    @Published var receivedRate = 0.0
    @Published var acquiredRate = 0.0
    @Published var maxReceiptGap = 0.0
    @Published var saveLatencyMs = 0.0
    @Published var storageMB = 0.0
    @Published var buffered = 0
    @Published var readErrors = 0
    @Published var identityStatus = "ECU software not checked"
    @Published var throttled = false
    @Published var displayTime = Date()
    @Published var automaticSegments = true
    @Published var segmentNumber = 1
    @Published var rolloverPending = false
    private var rollingPolicy = RollingRecordingPolicy()
    private var stopTrigger = "adapter_inactive"
    private var walkAwayDeadline: TimeInterval?
    private var saveTime: UIBackgroundTaskIdentifier = .invalid
    private var driveID = UUID().uuidString
    private var recordingLabel = "Phone drive"
    private var recordingStressRate: UInt32?
    private var restartAfterSave = false
    private var lastStorageSignal = 0.0
    private var lastStorageWarning = false
    private var adapterVersion: UInt8 = 2
    private var controlOutbox = ControlOutbox()
    private var commandStartedAt: Double?
    private var maximumCommandMs = 0.0
    private var maximumSaveMs = 0.0
    private var maximumQueuedCommands = 0
    private var notificationCount = 0
    private var receivedEnvelopes = Set<UInt8>()
    private var maximumFrameSamples = 0
    private var transportReady = false
    private var progress = AdapterProgress()
    private var lastProbe = 0.0
    private var latest = [UInt8: LiveMeasurement]()
    private var lastTicks = [UInt8: UInt32]()
    private var pendingACK: UInt32 = 0
    private var pendingPackets = 0
    private var lastFlush = ProcessInfo.processInfo.systemUptime
    private var uiTimer: Timer?
    private var rateStart = ProcessInfo.processInfo.systemUptime
    private var rateCount = 0
    private var rateFirst: (UInt32, UInt32)?
    private var rateLast: (UInt32, UInt32)?
    private var lastReceipt: Double?
    private var measuredMaxGap = 0.0
    private var measuredSaveLatency = 0.0
    private var adapterClockTick: UInt32 = 0
    private var adapterClockReceived = Date()
    func age(of reading: LiveMeasurement) -> Double {
        max(0, Double(adapterClockTick) - Double(reading.tick)) / 1000 + max(0, displayTime.timeIntervalSince(adapterClockReceived))
    }
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var controlCharacteristic: CBCharacteristic?
    private var journal: PhoneJournal?
    private var wantConnection = false
    private var adapterActive = false
    private var connectionTimeout: DispatchWorkItem?
    private var attempt = 0

    private func cancelTimeout() {
        attempt += 1
        connectionTimeout?.cancel(); connectionTimeout = nil
    }
    @Published private(set) var vinState: VINState = .unchecked
    @Published private(set) var savedCars = SavedCars()
    @Published var carToAdd: CarIdentity?
    var otherCar: CarIdentity? { ready ? vinState.otherCar : nil }
    var savedCarName: String? { otherCar.flatMap { savedCars.name(for: $0) } }
    var canAddCar: Bool { canIdentify && otherCar != nil && savedCarName == nil }
    func showAddCar() {
        if canAddCar { carToAdd = otherCar }
    }
    func addCar(_ car: CarIdentity, name: String) {
        guard carToAdd == car, otherCar == car, canAddCar,
              progress.fresh(at: ProcessInfo.processInfo.systemUptime) else {
            carToAdd = nil
            message = "Check the VIN again before adding a car."
            return
        }
        guard savedCars.add(car, name: name) else { return }
        carToAdd = nil
        message = "Profile saved. Wattune will select it automatically with this A0."
    }
    func forgetCar(_ car: CarIdentity) {
        savedCars.forget(car)
        if otherCar == car { message = "Profile removed from this iPhone." }
    }
    private enum Intent {
        case preview, record(String, Bool), scan
        var purpose: VINRequest.Purpose {
            switch self {
            case .preview: return .preview
            case .record: return .recording
            case .scan: return .scan
            }
        }
    }
    private var pendingVIN: (request: VINRequest, intent: Intent, deadline: Double, retries: Int)?
    private var previewPending = true
    var checkingVIN: Bool { vinState == .checking }
    var profile: VehicleProfile? { ready ? vinState.profile : nil }
    var vehicleName: String {
        if recording && simulated { return "Simulation" }
        if checkingVIN { return "Identifying car…" }
        if let name = savedCarName { return name }
        return profile?.name ?? (otherCar != nil || vinState == .unknown ? "Unknown car" : "No car selected")
    }
    var vehicleDetail: String {
        if recording && simulated { return "Generated data · No vehicle selected" }
        if !ready { return VINState.unchecked.detail }
        if recording && profile == nil { return "No verified VIN for this recording." }
        if savedCarName != nil { return "VIN recognized · Measurements and scans aren’t configured for this car yet." }
        return vinState.detail
    }
    var canIdentify: Bool {
        ready && adapterStatusConfirmed && !recording && !stopping && !rolloverPending &&
        !adapterActive && buffered == 0 && !faultScanning && !checkingVIN
    }
    func retryVIN() { if canIdentify { checkVIN(.preview) } }
    private func resetControlWrites() {
        controlOutbox.reset(); commandStartedAt = nil
        if pendingVIN?.request.purpose == .scan { faultMessage = "Disconnected before the VIN check finished." }
        pendingVIN = nil; vinState = .unchecked; previewPending = true; carToAdd = nil
        if journal == nil { latest = [:]; readings = [:]; simulated = false }
        identityStatus = "ECU software not checked"
    }
    private func checkVIN(_ intent: Intent, retries: Int = 1) {
        let now = ProcessInfo.processInfo.systemUptime
        guard canIdentify, progress.fresh(at: now), journal == nil else {
            if intent.purpose == .recording { message = "Could not start recording. Wait for an idle adapter." }
            if intent.purpose == .scan { faultMessage = "Wait for an idle adapter and retry." }
            return
        }
        previewPending = false; carToAdd = nil
        let request = VINRequest(purpose: intent.purpose, nonce: UInt32.random(in: 1...UInt32.max))
        pendingVIN = (request, intent, now + 4, retries)
        vinState = .checking; identityStatus = "ECU software not checked"
        message = intent.purpose == .recording ? "Verifying the VIN before recording…" : "Identifying the connected car…"
        send(request.command.op, stream: request.nonce, sequence: request.command.sequence)
    }
    private func finishVIN(_ state: VINState, receipt: Data? = nil) {
        guard let check = pendingVIN else { return }
        pendingVIN = nil
        vinState = state
        if state.otherCar != nil {
            latest = [:]; readings = [:]
            guard canIdentify, progress.fresh(at: ProcessInfo.processInfo.systemUptime), journal == nil else {
                vinState = .busy; message = vinState.detail
                if check.request.purpose == .scan { faultMessage = message }
                return
            }
            // A new car can be named even if it was discovered during a
            // start or scan. Never resume that operation for this VIN.
            message = check.request.purpose == .recording ? "Recording stopped because the vehicle changed." : vehicleDetail
            if check.request.purpose == .scan { faultMessage = "Scan cancelled. The connected car changed." }
            if savedCarName == nil { showAddCar() }
            return
        }
        guard state.profile != nil, let receipt = receipt else {
            latest = [:]; readings = [:]
            message = check.request.purpose == .recording ? "Recording did not start. " + state.detail : state.detail
            if check.request.purpose == .scan { faultMessage = state.detail }
            return
        }
        guard canIdentify, progress.fresh(at: ProcessInfo.processInfo.systemUptime), journal == nil else {
            vinState = .busy; message = vinState.detail
            if check.request.purpose == .scan { faultMessage = message }
            return
        }
        switch check.intent {
        case .preview:
            message = "Car identified. Wattune will verify the VIN again when you start."
        case .record(let label, let continuing):
            beginRecording(label: label, stressRate: nil, continuing: continuing, stream: check.request.nonce, receipt: receipt)
        case .scan:
            message = "VIN verified. Checking the vehicle for faults."
            beginFaultScan(run: check.request.nonce)
        }
    }
    private func receiveVIN(_ bytes: Data) {
        guard let check = pendingVIN, let result = check.request.result(bytes) else { return }
        guard ProcessInfo.processInfo.systemUptime < check.deadline else { finishVIN(.timeout); return }
        // A just-stopped collector may still have one read outstanding.
        if result == .busy, check.retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self = self, self.pendingVIN?.request.nonce == check.request.nonce else { return }
                guard self.ready, !self.adapterActive, self.buffered == 0 else { self.finishVIN(.busy); return }
                self.pendingVIN = nil; self.vinState = .unchecked
                self.checkVIN(check.intent, retries: check.retries - 1)
            }
        } else { finishVIN(result, receipt: bytes) }
    }
    private func failConnection(_ detail: String) {
        if faultScanning { faultFail("Disconnected during scan; previous saved results are unchanged.") }
        faultSupported = false; faultCharacteristic = nil
        resetControlWrites()
        cancelTimeout(); ready = false; controlCharacteristic = nil; wantConnection = false
        transportReady = false; adapterStatusConfirmed = false
        connectionStatus = "Bluetooth setup incomplete"
        message = detail
    }
    // Retry only transport stalls while the same recording is open. Never
    // bypass a pairing, protocol, or storage error. Wait for disconnect before
    // subscribing again, then replay the unacknowledged tail of this stream.
    private func retryTransport(_ detail: String) {
        let retry = (recording || rolloverPending) && retryCount < 3
        failConnection(detail)
        if retry {
            retryCount += 1
            wantConnection = true
            connectionStatus = "Reconnecting to adapter"
            message = "Bluetooth stalled. Reconnecting to recover buffered readings…"
        }
        if let device = peripheral {
            if device.state != .disconnected { central.cancelPeripheralConnection(device) }
            else if retry && central.state == .poweredOn { connect(device) }
        }
    }
    private func remember(_ device: CBPeripheral) {
        if !devices.contains(where: { $0.identifier == device.identifier }) { devices.append(device) }
    }
    private func armConnectionTimeout(_ device: CBPeripheral) {
        cancelTimeout()
        let token = attempt
        let timeout = DispatchWorkItem { [weak self, weak device] in
            guard let self = self, let device = device, self.attempt == token, !self.ready else { return }
            guard self.peripheral?.identifier == device.identifier else { return }
            self.retryTransport("Connection setup timed out. Keep the adapter powered and tap Find Wattune adapter to retry.")
        }
        connectionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)
    }
    private func discover(_ device: CBPeripheral) {
        resetControlWrites()
        ready = false; controlCharacteristic = nil
        transportReady = false; adapterStatusConfirmed = false; progress.lastStatusAt = nil
        device.delegate = self
        connectionStatus = "Bluetooth connected · setting up"
        message = "Checking the adapter’s recording service…"
        armConnectionTimeout(device)
        device.discoverServices([service])
    }
    private let service = CBUUID(string: BLEPacket.service)

    override init() {
        super.init()
        do {
            journal = try PhoneJournal.recover(); recording = journal != nil
            samples = journal?.count ?? 0; missing = journal?.missing ?? 0
            if let saved = journal {
                driveID = saved.identity.driveID
                recordingLabel = saved.identity.label
                segmentNumber = saved.identity.segment
                recordingStressRate = saved.identity.simulationRate
                automaticSegments = saved.identity.continuous
                continuity = saved.continuity
                simulated = saved.demo ?? (recordingStressRate != nil)
                if let intent = UserDefaults.standard.dictionary(forKey: stopKey),
                   (intent["stream"] as? NSNumber)?.uint32Value == saved.stream {
                    stopping = true
                    stopTrigger = intent["trigger"] as? String ?? "restored_stop"
                    // A restored stop may drain the old file. Never start
                    // fresh ECU requests on the strength of a stale intent.
                    restartAfterSave = false
                }
                message = "Recovered the local recording. Reconnecting to the adapter…"
                armWalkAwaySave()
            }
        } catch { message = error.localizedDescription }
        refreshFiles()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.publishReadings()
            self?.checkProgress()
            do { try self?.flushACK() } catch { self?.message = "Could not save readings: \(error.localizedDescription)" }
        }
        central = CBCentralManager(delegate: self, queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "Wattune.BLE.central.v1"])
    }
    private func endSaveTime() {
        guard saveTime != .invalid else { return }
        let task = saveTime
        saveTime = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }
    private func cancelWalkAwaySave() {
        walkAwayDeadline = nil
        endSaveTime()
    }
    private func armWalkAwaySave() {
        guard walkAwayDeadline == nil, let file = journal, file.demo == false,
              file.lastStatus?.identity == 2, !file.drained,
              file.shutdown.parkedAtDisconnect(lastSample: file.lastTick) else { return }
        // Let a transient disconnect recover first. iOS may suspend this
        // timer, in which case the foreground tick or journal restore resumes it.
        walkAwayDeadline = ProcessInfo.processInfo.systemUptime + 8
        saveTime = UIApplication.shared.beginBackgroundTask(withName: "Save parked recording") { [weak self] in
            self?.endSaveTime()
        }
    }
    private func checkProgress() {
        let now = ProcessInfo.processInfo.systemUptime
        if let check = pendingVIN, now >= check.deadline { finishVIN(.timeout) }
        if previewPending, canIdentify, progress.fresh(at: now), UIApplication.shared.applicationState == .active {
            checkVIN(.preview)
        }
        if let deadline = walkAwayDeadline, now >= deadline {
            walkAwayDeadline = nil
            defer { endSaveTime() }
            if let file = journal, file.shutdown.parkedAtDisconnect(lastSample: file.lastTick) {
                restartAfterSave = false
                rolloverPending = false
                stopTrigger = "parked_link_lost"
                finish(interrupted: true)
                return
            }
        }
        if rolloverPending, journal == nil, ready, adapterStatusConfirmed, progress.fresh(at: now), !adapterActive, buffered == 0, controlOutbox.pendingCount == 0, controlOutbox.inFlight == nil {
            rolloverPending = false
            start(label: recordingLabel, stressRate: recordingStressRate, continuing: true)
        }
        if let began = commandStartedAt, now - began >= 5 {
            retryTransport("A Bluetooth command stalled. The local recording is preserved. Reconnect the adapter to continue.")
            return
        }
        if transportReady && recording, let last = progress.lastStatusAt ?? progress.subscribedAt,
           now - last >= 12 {
            retryTransport("Adapter status is missing. Reconnect to collect any remaining readings.")
            return
        }
        if transportReady && !progress.fresh(at: now) {
            ready = false; adapterStatusConfirmed = false
            if !checkingVIN && (vinState.profile != nil || vinState.otherCar != nil) {
                carToAdd = nil; vinState = .unchecked; previewPending = true
            }
            if now - lastProbe >= 2 {
                send(3, stream: journal?.stream ?? 0); lastProbe = now
            }
        }
        guard let problem = progress.problem(at: now) else { return }
        switch problem {
        case .stopUnconfirmed:
            stopTimedOut = true
            message = "The adapter has not confirmed the stop. Retry stop, or Save as interrupted to keep the local file. Buffered readings may be missing."
        case .startUnconfirmed:
            message = "The adapter did not confirm recording. Stop and save this attempt as interrupted, then reconnect."
        case .noStatus, .statusLost:
            if transportReady {
                connectionStatus = "Bluetooth connected · adapter not responding"
                message = "Bluetooth is connected, but adapter status is missing. Vehicle data collection has not been confirmed. Reconnect the adapter."
            }
        }
    }
    private func flushACK() throws {
        guard let journal = journal, pendingACK > 0 else { return }
        let begin = ProcessInfo.processInfo.systemUptime
        try journal.flush() // ACK only after every preceding journal write is durable.
        measuredSaveLatency = (ProcessInfo.processInfo.systemUptime - begin) * 1000
        maximumSaveMs = max(maximumSaveMs, measuredSaveLatency)
        send(4, stream: journal.stream, sequence: pendingACK)
        pendingACK = 0; pendingPackets = 0; lastFlush = ProcessInfo.processInfo.systemUptime
    }
    private func publishReadings() {
        displayTime = Date(); readings = latest; maxReceiptGap = measuredMaxGap; saveLatencyMs = measuredSaveLatency
        if let journal = journal { samples = journal.count; missing = journal.missing; storageMB = journal.storageMB; continuity = journal.continuity }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - rateStart
        if elapsed >= 1 {
            receivedRate = Double(rateCount) / elapsed
            if let first = rateFirst, let last = rateLast, last.1 > first.1 {
                acquiredRate = Double(last.0 - first.0) * 1000 / Double(last.1 - first.1)
            } else { acquiredRate = 0 }
            rateStart = now; rateCount = 0; rateFirst = nil; rateLast = nil
        }
    }
    func refreshFiles() { files = PhoneJournal.files().filter { $0.lastPathComponent != "Active.wattune" } }
    func scan() {
        retryCount = 0
        guard central.state == .poweredOn else { message = "Enable Bluetooth in Settings."; return }
        // Scanning alone cannot find an adapter already connected to iOS:
        // a connected peripheral may no longer advertise.
        central.stopScan()
        if ready, let current = peripheral, current.state == .connected {
            remember(current)
            return // Do not replace a healthy status with "searching".
        }
        if let current = peripheral, current.state == .connected || current.state == .connecting {
            connect(current); return
        }
        devices = central.retrieveConnectedPeripherals(withServices: [service])
        if let value = UserDefaults.standard.string(forKey: "Wattune.adapter"),
           let id = UUID(uuidString: value),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            remember(known); connect(known); return
        }
        ready = false
        connectionStatus = "Searching for adapter"
        message = devices.isEmpty ? "Looking for the Wattune prototype adapter…" : "Select the adapter already connected to your iPhone."
        central.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        cancelTimeout()
        let token = attempt
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.attempt == token else { return }
            self.central.stopScan()
            self.connectionStatus = "Select an adapter"
            self.message = self.devices.isEmpty ? "No adapter found. Check USB power, then tap Find Wattune adapter again." : "Tap your Wattune adapter to connect."
        }
        connectionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    }
    func connect(_ device: CBPeripheral) {
        guard central.state == .poweredOn else { return }
        if recording, let current = peripheral, current.identifier != device.identifier { return }
        central.stopScan(); cancelTimeout()
        if let previous = peripheral, previous.identifier != device.identifier {
            central.cancelPeripheralConnection(previous)
        }
        remember(device)
        wantConnection = true; peripheral = device; device.delegate = self
        UserDefaults.standard.set(device.identifier.uuidString, forKey: "Wattune.adapter")
        if device.state == .connected { discover(device); return }
        ready = false; controlCharacteristic = nil
        connectionStatus = "Connecting to adapter"
        transportReady = false; adapterStatusConfirmed = false
        message = "Connecting. Complete the iPhone pairing prompt if one appears."
        armConnectionTimeout(device)
        if device.state == .disconnected {
            central.connect(device, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
        }
    }
    func start(label: String, stressRate: UInt32? = nil, continuing: Bool = false) {
        guard !faultScanning else { message = "Finish the fault scan before recording."; return }
        guard adapterVersion == 2 else { message = "Update the adapter firmware before using the expanded logger."; return }
        guard ready, adapterStatusConfirmed, progress.fresh(at: ProcessInfo.processInfo.systemUptime), journal == nil, !adapterActive else { message = "Wait for a responding, idle adapter before starting."; return }
        guard !checkingVIN, buffered == 0, !rolloverPending else { message = "Wait for the adapter to finish."; return }
        if stressRate == nil { checkVIN(.record(label, continuing)); return }
        previewPending = false; vinState = .unchecked; carToAdd = nil
        beginRecording(label: label, stressRate: stressRate, continuing: continuing,
                       stream: UInt32.random(in: 1...UInt32.max), receipt: nil)
    }
    private func beginRecording(label: String, stressRate: UInt32?, continuing: Bool, stream: UInt32, receipt: Data?) {
        do {
            if !continuing { driveID = UUID().uuidString; segmentNumber = 1 }
            else { segmentNumber += 1 }
            recordingLabel = label; recordingStressRate = stressRate
            restartAfterSave = false; rollingPolicy = RollingRecordingPolicy()
            stopTrigger = "adapter_inactive"
            lastStorageSignal = 0; lastStorageWarning = false
            journal = try PhoneJournal(label: label, stream: stream, driveID: driveID, segment: segmentNumber,
                                       continuous: automaticSegments, simulationRate: stressRate, vinReceipt: receipt)
            UserDefaults.standard.removeObject(forKey: stopKey)
            continuity = AcquisitionContinuity(); retryCount = 0; throttled = false
            recording = true; stopping = false; samples = 0; missing = 0
            stopTimedOut = false; progress.startAt = ProcessInfo.processInfo.systemUptime; progress.stopAt = nil
            latest = [:]; readings = [:]; lastTicks = [:]; pendingACK = 0; pendingPackets = 0
            rateCount = 0; rateStart = ProcessInfo.processInfo.systemUptime; rateFirst = nil; rateLast = nil
            notificationCount = 0; maximumFrameSamples = 0; maximumCommandMs = 0; maximumSaveMs = 0; maximumQueuedCommands = 0
            receivedEnvelopes = []
            lastReceipt = nil; measuredMaxGap = 0; maxReceiptGap = 0; adapterClockTick = 0; adapterClockReceived = Date(); buffered = 0; readErrors = 0; saveLatencyMs = 0
            send(stressRate == nil ? 1 : 6, stream: stream, sequence: stressRate ?? 0)
            message = stressRate == nil ? "Checking ECU software and supported measurements…" : "Starting SIMULATED throughput test. No phone-initiated vehicle reads."
        } catch { message = error.localizedDescription }
    }
    func stop() {
        restartAfterSave = false; rolloverPending = false
        if pendingVIN?.request.purpose == .recording {
            pendingVIN = nil; vinState = .unchecked; message = "Recording cancelled."
        }
        if !stopping { stopTrigger = "manual" }
        requestStop()
    }
    private func requestStop() {
        guard let journal = journal else { return }
        stopping = true
        UserDefaults.standard.set(["stream": NSNumber(value: journal.stream), "trigger": stopTrigger], forKey: stopKey)
        stopTimedOut = false; progress.stopAt = ProcessInfo.processInfo.systemUptime
        if transportReady {
            send(2, stream: journal.stream)
            message = "Stopping and saving buffered readings…"
        } else {
            message = "Disconnected. Reconnect to collect the buffer, or save as interrupted."
        }
    }
    func saveInterrupted() {
        restartAfterSave = false; rolloverPending = false
        stopTrigger = "manual_recovery"
        if transportReady, let journal = journal { send(2, stream: journal.stream) }
        finish(interrupted: true)
    }
    private func finish(interrupted: Bool) {
        guard let journal = journal else { return }
        defer { cancelWalkAwaySave() }
        do {
            // A restored journal may already contain the entire adapter tail
            // even if the previous process lost its final ACK in transit.
            if !interrupted, journal.drained, journal.lastSequence > 0 {
                pendingACK = journal.lastSequence
            }
            try flushACK()
            _ = try journal.finish(interrupted: interrupted, transport: [
                "stop_trigger": stopTrigger,
                "last_sequence": journal.lastSequence,
                "last_adapter_sequence": journal.lastStatus?.sequence ?? 0,
                "last_adapter_buffer": journal.lastStatus?.buffered ?? -1,
                "last_adapter_active": journal.lastStatus?.active ?? false,
                "last_sample_ms": journal.lastTick,
                "last_status_ms": journal.lastStatus?.tick ?? 0,
                "notification_count": notificationCount, "maximum_samples_per_notification": maximumFrameSamples,
                "notification_versions": receivedEnvelopes.sorted(),
                "maximum_command_response_ms": maximumCommandMs, "maximum_save_ms": maximumSaveMs,
                "maximum_pending_commands": maximumQueuedCommands
            ])
            if interrupted {
                // Persist cleanup so a disconnected adapter can be reused later.
                // A previous stream identifier cannot clear a different stream.
                UserDefaults.standard.set(NSNumber(value: journal.stream), forKey: "Wattune.abandonedStream")
                send(5, stream: journal.stream)
            } else {
                // The file may finish before the final ATT write response. Keep
                // its durable ACK available if the link drops at that instant.
                UserDefaults.standard.set(NSNumber(value: journal.stream), forKey: "Wattune.finishedStream")
                UserDefaults.standard.set(NSNumber(value: journal.lastSequence), forKey: "Wattune.finishedSequence")
            }
            publishReadings()
            UserDefaults.standard.removeObject(forKey: stopKey)
            self.journal = nil; recording = false; stopping = false; refreshFiles()
            previewPending = false
            rolloverPending = restartAfterSave && !interrupted && automaticSegments
            restartAfterSave = false
            stopTimedOut = false; progress.finished()
            Task { @MainActor in DriveSync.shared.refresh() }
            message = journal.count == 0 ? "No measurements received. The empty session was saved; check the car connection and ignition before retrying." : (interrupted ? "Saved as interrupted. Missing data has not been filled in." : "Saved on your iPhone. Google Drive will upload it automatically when connected and enabled.")
            if interrupted && stopTrigger == "parked_link_lost" {
                message = "Auto-saved after parking. Bluetooth disconnected before the adapter confirmed the last readings."
            }
        } catch { message = "Could not finish saving: \(error.localizedDescription)" }
    }
    private func send(_ op: UInt8, stream: UInt32, sequence: UInt32 = 0) {
        guard transportReady else { return }
        guard controlOutbox.enqueue(ControlCommand(op: op, stream: stream, sequence: sequence, version: adapterVersion)) else {
            message = "Bluetooth command queue is full. Reconnect before continuing."; return
        }
        maximumQueuedCommands = max(maximumQueuedCommands, controlOutbox.pendingCount)
        pumpControlWrites()
    }
    private func pumpControlWrites() {
        guard transportReady, let peripheral = peripheral, peripheral.state == .connected,
              let characteristic = controlCharacteristic, let command = controlOutbox.next() else { return }
        commandStartedAt = ProcessInfo.processInfo.systemUptime
        peripheral.writeValue(command.bytes, for: characteristic, type: .withResponse)
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            resetControlWrites()
            cancelTimeout(); ready = false; controlCharacteristic = nil
            transportReady = false; adapterStatusConfirmed = false
            connectionStatus = "Bluetooth unavailable"
            armWalkAwaySave()
            message = central.state == .unauthorized ? "Allow Bluetooth access in Settings." : "Bluetooth is unavailable. Any saved phone readings remain on disk."
            return
        }
        if let current = peripheral {
            connect(current)
        } else if let value = UserDefaults.standard.string(forKey: "Wattune.adapter"),
                  let id = UUID(uuidString: value), let saved = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(saved)
        }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let savedID = UserDefaults.standard.string(forKey: "Wattune.adapter"),
              let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first(where: { $0.identifier.uuidString == savedID }) else { return }
        peripheral = restored; restored.delegate = self; wantConnection = true
        remember(restored)
        if central.state == .poweredOn { connect(restored) }
    }
    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        remember(device)
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        discover(peripheral)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        retryTransport(error?.localizedDescription ?? "Connection failed. Tap the adapter to retry.")
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        if faultScanning { faultFail("Disconnected during scan. Previous results remain saved.") }
        faultSupported = false; faultCharacteristic = nil
        resetControlWrites()
        cancelTimeout(); ready = false; controlCharacteristic = nil
        transportReady = false; adapterStatusConfirmed = false
        // Preserve explicit setup errors instead of masking them with scanning.
        armWalkAwaySave()
        if wantConnection && central.state == .poweredOn {
            connect(peripheral)
        } else {
            connectionStatus = "Bluetooth disconnected"
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        if let error = error { failConnection(error.localizedDescription); return }
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else { failConnection("Wattune BLE service is missing."); return }
        peripheral.discoverCharacteristics([CBUUID(string: BLEPacket.data), CBUUID(string: BLEPacket.control), faultUUID], for: found)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        if let error = error { failConnection(error.localizedDescription); return }
        faultCharacteristic = service.characteristics?.first { $0.uuid == faultUUID }; faultSupported = faultCharacteristic != nil
        controlCharacteristic = service.characteristics?.first { $0.uuid == CBUUID(string: BLEPacket.control) }
        guard controlCharacteristic != nil, let data = service.characteristics?.first(where: { $0.uuid == CBUUID(string: BLEPacket.data) }) else {
            failConnection("The adapter is missing the required Bluetooth characteristics."); return
        }
        connectionStatus = "Bluetooth connected · enabling readings"
        message = "Enabling readings. Complete pairing on your iPhone if prompted."
        peripheral.setNotifyValue(true, for: data)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier,
              characteristic.uuid == CBUUID(string: BLEPacket.data) else { return }
        if let error = error { failConnection("Pairing or subscription failed: \(error.localizedDescription). Tap Find Wattune adapter to retry."); return }
        transportReady = characteristic.isNotifying && controlCharacteristic != nil
        guard transportReady else { failConnection("Readings are not enabled. Tap Find Wattune adapter to retry."); return }
        ready = false; adapterStatusConfirmed = false
        progress.subscribed(at: ProcessInfo.processInfo.systemUptime)
        lastProbe = ProcessInfo.processInfo.systemUptime
        connectionStatus = "Bluetooth connected · waiting for adapter"
        message = "Connected. Waiting for adapter status…"
        send(7, stream: 0, sequence: 1) // Fallback for app 0.3.2 firmware.
        send(7, stream: 0, sequence: 2) // Prefer ordered bit-packed envelopes on newer firmware.
        if journal == nil,
           let savedStream = UserDefaults.standard.object(forKey: "Wattune.finishedStream") as? NSNumber,
           let savedSequence = UserDefaults.standard.object(forKey: "Wattune.finishedSequence") as? NSNumber {
            send(4, stream: savedStream.uint32Value, sequence: savedSequence.uint32Value)
        }
        if let abandoned = UserDefaults.standard.object(forKey: "Wattune.abandonedStream") as? NSNumber {
            send(5, stream: abandoned.uint32Value)
        }
        if let journal = journal {
            send(3, stream: journal.stream)
            if stopping {
                progress.stopAt = ProcessInfo.processInfo.systemUptime
                send(2, stream: journal.stream)
            }
        } else { send(3, stream: 0) }
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if peripheral.identifier == self.peripheral?.identifier, characteristic.uuid == faultUUID {
            guard faultScanning, faultBusy else { return }
            if let error = error { faultFail(error.localizedDescription) } else { peripheral.readValue(for: characteristic) }
            return
        }
        guard peripheral.identifier == self.peripheral?.identifier,
              characteristic.uuid == CBUUID(string: BLEPacket.control), controlOutbox.inFlight != nil else { return }
        if let began = commandStartedAt { maximumCommandMs = max(maximumCommandMs, (ProcessInfo.processInfo.systemUptime - began) * 1000) }
        controlOutbox.completed(); commandStartedAt = nil
        if let error = error {
            retryTransport("Bluetooth command failed: \(error.localizedDescription). The journal is preserved.")
            return
        }
        pumpControlWrites()
        checkProgress()
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        if characteristic.uuid == faultUUID {
            if let error = error { faultFail(error.localizedDescription) }
            else if let bytes = characteristic.value { faultReceive(bytes) }
            return
        }
        if let error = error { message = error.localizedDescription; return }
        guard characteristic.uuid == CBUUID(string: BLEPacket.data), let bytes = characteristic.value else { return }
        if bytes.starts(with: [0x57, 5]) { receiveVIN(bytes); return }
        do {
            let packets = try BLEPacket.notification(bytes) // Validate the whole frame before saving any part.
            if let format = bytes.dropFirst().first { receivedEnvelopes.insert(format) }
            notificationCount += 1
            maximumFrameSamples = max(maximumFrameSamples, packets.filter { $0.kind == 1 }.count)
            for packet in packets { try acceptPacket(packet) }
            if pendingPackets >= 16 || ProcessInfo.processInfo.systemUptime - lastFlush >= 0.05 { try flushACK() }
            if journal?.drained == true { finish(interrupted: !stopping) }
            checkRollover()
            checkProgress()
        } catch {
            restartAfterSave = false; rolloverPending = false
            message = "Recording paused: \(error.localizedDescription)"
            if let journal = journal { send(2, stream: journal.stream) }
            // No ACK: a sample that could not be saved remains in the bounded
            // adapter buffer. User can reconnect or export the interrupted log.
        }
    }
    private func acceptPacket(_ packet: BLEPacket) throws {
        adapterVersion = packet.version
        if packet.kind == 2 {
            progress.status(at: ProcessInfo.processInfo.systemUptime, matchingRecording: packet.stream == journal?.stream, recordingActive: packet.active)
            if packet.stream == journal?.stream && !packet.active { stopTimedOut = false }
            simulated = packet.demo; adapterStatusConfirmed = true; ready = transportReady && packet.version == 2
            cancelTimeout(); connectionStatus = "Bluetooth connected · adapter responding"
            adapterActive = packet.active; buffered = packet.buffered; readErrors = packet.readErrors; throttled = packet.throttled
            if let file = journal, packet.stream == file.stream {
                if !packet.demo, let car = file.verifiedProfile { vinState = .matched(car) }
                identityStatus = packet.demo ? "Simulation · No ECU check" : ["ECU software not checked", "Checking ECU software…", "ECU software matched", "ECU software mismatch · VW reads disabled", "ECU software unavailable · VW reads disabled"][Int(packet.identity)]
            } else if journal == nil {
                identityStatus = otherCar == nil ? "ECU software checked at recording start" : "No ECU measurement plan for this car"
            }
        }
        guard let journal = journal else {
            if packet.kind == 2, packet.active, !rolloverPending {
                if pendingVIN != nil { finishVIN(.busy) }
                carToAdd = nil; vinState = .unchecked
                message = "Adapter has an existing stream. Recover its recording before starting another."
            }
            return
        }
        // Ignore a status already queued before START. The requested stream
        // identifier prevents old data being assigned to a new phone session.
        if journal.lastStatus == nil && packet.stream != journal.stream { return }
        let added = try journal.accept(packet)
        if added && walkAwayDeadline != nil { cancelWalkAwaySave() }
        if packet.tick >= adapterClockTick { adapterClockTick = packet.tick; adapterClockReceived = Date() }
        if packet.kind == 2, packet.active, !packet.demo, packet.identity == 2,
           ready, !stopping, !packet.throttled, journal.missing == 0,
           journal.shutdown.shouldStop(at: packet.tick, lastSample: journal.lastTick,
               caughtUp: packet.buffered == 0 && packet.sequence == journal.lastSequence) {
            stopTrigger = "parked_ecu_silent"
            restartAfterSave = false
            requestStop()
        }
        if packet.kind == 1 {
            pendingACK = max(pendingACK, packet.sequence); pendingPackets += 1
            if added, let definition = packet.definition {
                retryCount = 0
                let now = ProcessInfo.processInfo.systemUptime
                let interval = lastTicks[definition.id].map { Double(packet.tick - $0) / 1000 }
                lastTicks[definition.id] = packet.tick
                latest[definition.id] = LiveMeasurement(value: packet.value, received: Date(), tick: packet.tick, interval: interval)
                if definition.id == 2 { rollingPolicy.observeSpeed(packet.value, tick: packet.tick) }
                if let previous = lastReceipt { measuredMaxGap = max(measuredMaxGap, now - previous) }
                lastReceipt = now; rateCount += 1
                if rateFirst == nil { rateFirst = (packet.sequence, packet.tick) }
                rateLast = (packet.sequence, packet.tick)
            }
        }
        if packet.kind == 2 {
            if stopping {
                message = stopTimedOut ? "Stop not confirmed. Retry stop, or Save as interrupted." : "Stopping and saving buffered readings…"
            } else {
                message = journal.count == 0 && packet.active ? "Waiting for supported readings. Check ignition and the adapter connection." : (packet.throttled ? "Buffer under pressure. Some channels may pause." : (packet.active ? "Recording on your iPhone." : "Adapter stopped. Saving remaining readings…"))
            }
        }
    }

    private func checkRollover() {
        guard let journal = journal, !stopping else { return }
        let warning = journal.bytesWritten >= RollingRecordingPolicy.capacity * 9 / 10
        let now = ProcessInfo.processInfo.systemUptime
        if warning != lastStorageWarning || (warning && now - lastStorageSignal >= 5) {
            send(8, stream: journal.stream, sequence: warning ? 90 : 0)
            lastStorageWarning = warning; lastStorageSignal = now
        }
        // The byte cap always stops collection, even with automatic restart off.
        let caughtUp = ready && adapterActive && !throttled && buffered < 256 &&
            journal.lastSequence >= (journal.lastStatus?.sequence ?? UInt32.max) &&
            progress.fresh(at: now)
        if journal.bytesWritten >= RollingRecordingPolicy.stopAt ||
            (automaticSegments && caughtUp && rollingPolicy.shouldRoll(bytes: journal.bytesWritten, tick: adapterClockTick)) {
            restartAfterSave = automaticSegments && adapterActive
            stopTrigger = journal.bytesWritten >= RollingRecordingPolicy.stopAt ? "file_limit" : "stationary_rollover"
            requestStop()
        }
    }

}
