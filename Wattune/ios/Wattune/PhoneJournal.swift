import Foundation

// Every sample is flushed before its BLE acknowledgement. Keep this queue on
// the CoreBluetooth main queue: no concurrent journal writes or ACK races.
final class PhoneJournal {
    static let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Wattune recordings", isDirectory: true)
    let url: URL
    let stream: UInt32
    private var handle: FileHandle?
    private var seen = [UInt32: Data]()
    private(set) var lastSequence: UInt32 = 0
    private(set) var lastTick: UInt32 = 0
    private(set) var missing: UInt32 = 0
    private(set) var count = 0
    private(set) var lastStatus: BLEPacket?
    private(set) var demo: Bool?
    private var bytesWritten: UInt64 = 0
    var drained: Bool { lastStatus.map { !$0.active && $0.sequence == lastSequence && count > 0 } ?? false }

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
    init(label: String, stream: UInt32) throws {
        try Self.prepareDirectory()
        self.stream = stream
        url = Self.directory.appendingPathComponent("Active.wattune")
        guard !FileManager.default.fileExists(atPath: url.path) else { throw WireError.invalid("Save or recover the previous recording first.") }
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw WireError.invalid("Cannot create the phone recording.")
        }
        handle = try FileHandle(forWritingTo: url)
        try append(["type": "session", "schema": 1, "id": UUID().uuidString,
                    "created_utc": Self.timestamp(), "vehicle_profile": "jetta-gli",
                    "label": String((label.isEmpty ? "Phone drive" : label).prefix(80)), "stream_id": stream])
    }
    private init(existing: URL) throws {
        url = existing
        let data = try Data(contentsOf: existing)
        guard data.count <= 64 * 1024 * 1024, data.last == 10 else {
            throw WireError.invalid("The saved journal has an incomplete tail. Export it for recovery; it has not been overwritten.")
        }
        let rows = try data.split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        guard let header = rows.first ?? nil, header["type"] as? String == "session",
              let id = header["stream_id"] as? NSNumber, id.uint32Value != 0 else { throw WireError.invalid("Invalid saved recording.") }
        stream = id.uint32Value
        for row in rows.dropFirst() {
            guard let row = row else { throw WireError.invalid("Invalid journal line.") }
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
    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
    private func append(_ row: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]); data.append(10)
        guard bytesWritten + UInt64(data.count) <= 64 * 1024 * 1024, let handle = handle else { throw WireError.invalid("Recording storage limit reached or file closed.") }
        try handle.write(contentsOf: data); try handle.synchronize()
        bytesWritten += UInt64(data.count)
    }
    // Validate without mutating the durable state; only commit after the write.
    private func check(_ packet: BLEPacket) throws -> Bool {
        guard packet.stream == stream else { throw WireError.invalid("The adapter stream changed. Save this recording as interrupted.") }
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
        demo = packet.demo
        if packet.kind == 2 { lastStatus = packet }
        else {
            missing += packet.sequence - lastSequence - 1
            lastSequence = packet.sequence; lastTick = packet.tick; seen[packet.sequence] = packet.bytes; count += 1
        }
        return true
    }
    @discardableResult func accept(_ packet: BLEPacket) throws -> Bool {
        guard try check(packet) else { return false } // already persisted; caller may ACK again
        try append(["type": "packet", "received_utc": Self.timestamp(), "packet_hex": packet.bytes.hex])
        return try validate(packet)
    }
    func finish(interrupted: Bool) throws -> URL {
        try append(["type": "end", "reason": interrupted ? "interrupted" : "stopped"])
        try handle?.close(); handle = nil
        let destination = Self.directory.appendingPathComponent("Wattune-\(UUID().uuidString).wattune")
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }
    deinit { try? handle?.close() }
}
