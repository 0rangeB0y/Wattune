import Foundation

// Batches are flushed before cumulative BLE acknowledgements. Keep this queue on
// the CoreBluetooth main queue: no concurrent journal writes or ACK races.
final class PhoneJournal {
    static let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Wattune recordings", isDirectory: true)
    let url: URL
    let stream: UInt32
    let identity: RecordingIdentity
    let verifiedProfile: VehicleProfile?
    private(set) var continuity = AcquisitionContinuity()
    private(set) var shutdown = ParkedShutdown()
    private var handle: FileHandle?
    private var seen = [UInt32: Data]()
    private var seenOrder = [UInt32](repeating: 0, count: 4096)
    private(set) var lastSequence: UInt32 = 0
    private(set) var lastTick: UInt32 = 0
    private(set) var missing: UInt32 = 0
    private(set) var count = 0
    private(set) var lastStatus: BLEPacket?
    private(set) var demo: Bool?
    private var wireVersion: UInt8?
    private(set) var bytesWritten: UInt64 = 0
    var storageMB: Double { Double(bytesWritten) / (1024 * 1024) }
    var drained: Bool { lastStatus.map { !$0.active && $0.sequence == lastSequence } ?? false }

    static func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }
    static func files() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "wattune" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    static func recover() throws -> PhoneJournal? {
        try prepareDirectory()
        let active = directory.appendingPathComponent("Active.wattune")
        return FileManager.default.fileExists(atPath: active.path) ? try PhoneJournal(existing: active) : nil
    }
    init(label: String, stream: UInt32, driveID: String = UUID().uuidString, segment: Int = 1,
         continuous: Bool = false, simulationRate: UInt32? = nil, vinReceipt: Data?) throws {
        // Simulations use the GLI channel layout only, never a verified vehicle.
        if let rate = simulationRate {
            guard [200, 400].contains(rate), vinReceipt == nil else { throw WireError.invalid("Invalid simulation request.") }
            verifiedProfile = nil
        } else {
            guard let bytes = vinReceipt,
                  let selected = VINRequest(purpose: .recording, nonce: stream).result(bytes)?.profile else {
                throw WireError.invalid("VIN verification required for this recording.")
            }
            verifiedProfile = selected
        }
        let layout = verifiedProfile ?? .gli
        try Self.prepareDirectory()
        self.stream = stream
        url = Self.directory.appendingPathComponent("Active.wattune")
        guard !FileManager.default.fileExists(atPath: url.path) else { throw WireError.invalid("Save or recover the previous recording first.") }
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw WireError.invalid("Cannot create the phone recording.")
        }
        handle = try FileHandle(forWritingTo: url)
        var header: [String: Any] = ["type": "session", "schema": 1, "id": UUID().uuidString,
                    "created_utc": Self.timestamp(), "vehicle_profile": layout.rawValue,
                    "label": String((label.isEmpty ? "Phone drive" : label).prefix(80)), "stream_id": stream,
                    "drive_id": driveID, "segment_index": segment, "campaign": layout.campaign,
                    "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                    "app_build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                    "continuous": continuous, "simulation_rate": simulationRate ?? 0,
                    "ble_transport": "ordered-v4-bounded-controls"]
        if let receipt = vinReceipt { header["vin_check"] = receipt.hex }
        identity = RecordingIdentity(header: header)
        try append(header)
    }
    private init(existing: URL) throws {
        url = existing
        let reader = try FileHandle(forReadingFrom: existing)
        defer { try? reader.close() }
        var pending = Data()
        var totalBytes = 0
        func nextRow() throws -> [String: Any]? {
            while true {
                if let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    guard line.count <= 8192, let row = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw WireError.invalid("Invalid journal line.") }
                    return row
                }
                guard pending.count <= 8192 else { throw WireError.invalid("Oversized journal line.") }
                let chunk = try reader.read(upToCount: 65536) ?? Data()
                if chunk.isEmpty {
                    guard pending.isEmpty else { throw WireError.invalid("The saved journal has an incomplete tail. Export it for recovery; it has not been overwritten.") }
                    return nil
                }
                totalBytes += chunk.count
                guard totalBytes <= 64 * 1024 * 1024 else { throw WireError.invalid("Recording exceeds the storage limit.") }
                pending.append(chunk)
            }
        }
        guard let header = try nextRow(), header["type"] as? String == "session",
              let id = header["stream_id"] as? NSNumber, id.uint32Value != 0 else { throw WireError.invalid("Invalid saved recording.") }
        stream = id.uint32Value
        verifiedProfile = VINRequest.verifiedProfile(header: header, stream: id.uint32Value, simulated: false)
        identity = RecordingIdentity(header: header)
        while let row = try nextRow() {
            // A crash after the final durable footer but before rename is recoverable.
            if row["type"] as? String == "end" {
                let saved = Self.directory.appendingPathComponent("Recovered-\(UUID().uuidString).wattune")
                try FileManager.default.moveItem(at: existing, to: saved)
                throw WireError.invalid("The completed recording was recovered. Reopen Wattune to start a new one.")
            }
            guard let hex = row["packet_hex"] as? String, let bytes = Data(hex: hex) else { throw WireError.invalid("Invalid journal packet.") }
            _ = try validate(BLEPacket(bytes))
        }
        handle = try FileHandle(forWritingTo: existing)
        bytesWritten = try handle!.seekToEnd()
    }
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    static func timestamp() -> String { timestampFormatter.string(from: Date()) }
    private func append(_ row: [String: Any], durable: Bool = true) throws {
        var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]); data.append(10)
        let limit: UInt64 = row["type"] as? String == "end" ? 64 * 1024 * 1024 : 64 * 1024 * 1024 - 1024
        guard bytesWritten + UInt64(data.count) <= limit, let handle = handle else { throw WireError.invalid("Recording storage limit reached or file closed.") }
        try handle.write(contentsOf: data); if durable { try handle.synchronize() }
        bytesWritten += UInt64(data.count)
    }
    // Validate before appending. ACKs follow flush(), never just this in-memory state.
    private func check(_ packet: BLEPacket) throws -> Bool {
        guard packet.stream == stream else { throw WireError.invalid("The adapter stream changed. Save this recording as interrupted.") }
        if let wireVersion = wireVersion, packet.version != wireVersion { throw WireError.invalid("Wire format changed during recording.") }
        if verifiedProfile != nil && packet.demo { throw WireError.invalid("Simulation cannot carry a verified profile.") }
        if let demo = demo, packet.demo != demo { throw WireError.invalid("Recording source changed.") }
        if packet.kind == 2 {
            guard packet.sequence >= lastSequence, packet.sequence >= (lastStatus?.sequence ?? 0) else { throw WireError.invalid("Adapter status moved backwards.") }
            return true
        }
        guard lastStatus != nil else { throw WireError.invalid("Missing adapter clock anchor.") }
        if let original = seen[packet.sequence] {
            guard original == packet.bytes else { throw WireError.invalid("Conflicting duplicate measurement.") }
            return false
        }
        guard packet.sequence > lastSequence, packet.tick >= lastTick else { throw WireError.invalid("Measurements arrived out of order.") }
        return true
    }
    @discardableResult private func validate(_ packet: BLEPacket) throws -> Bool {
        guard try check(packet) else { return false }
        demo = packet.demo; wireVersion = packet.version
        if packet.kind == 2 {
            lastStatus = packet
            continuity.status(throttled: packet.throttled)
        }
        else {
            if let id = packet.definition?.id {
                continuity.observe(id: id, tick: packet.tick)
                if id == 1 || id == 2 || id == 23 {
                    shutdown.observe(id: id, value: packet.value, tick: packet.tick)
                }
            }
            missing += packet.sequence - lastSequence - 1
            lastSequence = packet.sequence; lastTick = packet.tick
            let slot = count % seenOrder.count
            seen.removeValue(forKey: seenOrder[slot]); seenOrder[slot] = packet.sequence
            seen[packet.sequence] = packet.bytes; count += 1
        }
        return true
    }
    @discardableResult func accept(_ packet: BLEPacket) throws -> Bool {
        guard try check(packet) else { return false } // already persisted; caller may ACK again
        try append(["type": "packet", "received_utc": Self.timestamp(), "packet_hex": packet.bytes.hex], durable: false)
        return try validate(packet)
    }
    func flush() throws { guard let handle = handle else { throw WireError.invalid("Recording is closed.") }; try handle.synchronize() }
    func finish(interrupted: Bool, transport: [String: Any] = [:]) throws -> URL {
        // An interrupted save can leave a known unreceived tail. While live
        // that tail is backlog, not loss. Count it only when closing the file.
        let produced = max(lastStatus?.sequence ?? 0, lastSequence)
        let finalMissing = missing + (produced - lastSequence)
        let continuityData = try JSONSerialization.jsonObject(with: JSONEncoder().encode(continuity))
        try append(["type": "end", "reason": interrupted ? "interrupted" : "stopped", "transport": transport,
                    "continuity": continuityData, "sequence_gaps": finalMissing])
        missing = finalMissing
        try handle?.close(); handle = nil
        let destination = Self.directory.appendingPathComponent("Wattune-\(UUID().uuidString).wattune")
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }
    deinit { try? handle?.close() }
}
