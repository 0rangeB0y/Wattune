import Foundation

enum RecordingSource: String, CaseIterable, Sendable {
    case car = "Car"
    case simulation = "Simulation"
    case unknown = "Unknown"
}

// This is only the saved footer, not an integrity or vehicle-health verdict.
enum RecordingEnding: String, Sendable {
    case stopped = "Stopped"
    case interrupted = "Interrupted"
    case unknown = "Unknown"
}

struct RecordingSummary: Identifiable, Sendable {
    var id: URL { url }
    let url: URL
    let label: String
    let date: Date
    let sizeBytes: Int64
    let driveID: String?
    let segmentIndex: Int?
    let source: RecordingSource
    let ending: RecordingEnding
    var continuity: AcquisitionContinuity? = nil
    var lostPackets: UInt32? = nil
    var stopTrigger: String? = nil
    var verifiedProfile: VehicleProfile? = nil
}

struct RecordingGroup: Identifiable, Sendable {
    let id: String
    let label: String
    // Most recent segment date sorts active/recent trips to the top.
    let date: Date
    let recordings: [RecordingSummary]
    var sizeBytes: Int64 { recordings.reduce(0) { $0 + $1.sizeBytes } }
    var source: RecordingSource {
        guard let first = recordings.first?.source,
              recordings.allSatisfy({ $0.source == first }) else { return .unknown }
        return first
    }
}

enum RecordingCatalog {
    static let readLimit = 16 * 1024

    // Call off the main actor. Each file needs at most a 16 KiB prefix and tail;
    // measurement rows are never scanned to populate the recording library.
    static func scan(directory: URL) -> [RecordingSummary] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return files.compactMap { url -> RecordingSummary? in
            guard !Task.isCancelled else { return nil }
            guard url.pathExtension.lowercased() == "wattune",
                  url.lastPathComponent.lowercased() != "active.wattune" else { return nil }
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile != false, values?.isSymbolicLink != true else { return nil }
            let fallback = RecordingSummary(url: url, label: "Untitled recording",
                date: values?.contentModificationDate ?? .distantPast,
                sizeBytes: Int64(values?.fileSize ?? 0), driveID: nil, segmentIndex: nil,
                source: .unknown, ending: .unknown)
            return (try? read(url, fallback: fallback)) ?? fallback
        }.sorted(by: newestFirst)
    }

    static func groups(_ recordings: [RecordingSummary]) -> [RecordingGroup] {
        let buckets = Dictionary(grouping: recordings) { recording in
            recording.driveID.map { "drive:\($0)" } ?? "file:\(recording.url.absoluteString)"
        }
        return buckets.map { key, values in
            let ordered = values.sorted {
                let a = $0.segmentIndex ?? Int.max, b = $1.segmentIndex ?? Int.max
                if a != b { return a < b }
                if $0.date != $1.date { return $0.date < $1.date }
                return $0.url.absoluteString < $1.url.absoluteString
            }
            return RecordingGroup(id: key, label: ordered.first?.label ?? "Untitled recording",
                date: values.map(\.date).max() ?? .distantPast, recordings: ordered)
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id < $1.id
        }
    }

    private static func newestFirst(_ a: RecordingSummary, _ b: RecordingSummary) -> Bool {
        if a.date != b.date { return a.date > b.date }
        return a.url.absoluteString < b.url.absoluteString
    }

    private static func row(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        // Formatters are local: simultaneous background scans share no mutable state.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = formatter.date(from: text) { return result }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private static func read(_ url: URL, fallback: RecordingSummary) throws -> RecordingSummary {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let prefix = try handle.read(upToCount: readLimit) ?? Data()
        guard let firstNewline = prefix.firstIndex(of: 10),
              let header = row(Data(prefix[..<firstNewline])),
              header["type"] as? String == "session" else { return fallback }
        let name = (header["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let driveID = (header["drive_id"] as? String).flatMap(UUID.init(uuidString:))?.uuidString
        let index = (header["segment_index"] as? NSNumber).flatMap { number -> Int? in
            let value = number.doubleValue
            return value >= 1 && value <= 1_000_000 && value.rounded() == value ? Int(value) : nil
        }
        var source: RecordingSource = .unknown
        var verifiedProfile: VehicleProfile?
        let rest = prefix[prefix.index(after: firstNewline)...]
        if let packetEnd = rest.firstIndex(of: 10), let packetRow = row(Data(rest[..<packetEnd])),
           packetRow["type"] as? String == "packet", let hex = packetRow["packet_hex"] as? String,
           let bytes = Data(hex: hex), let packet = try? BLEPacket(bytes) {
            source = packet.demo ? .simulation : .car
            verifiedProfile = VINRequest.verifiedProfile(header: header, stream: packet.stream, simulated: packet.demo)
        }
        let offset = size > UInt64(readLimit) ? size - UInt64(readLimit) : 0
        try handle.seek(toOffset: offset)
        let tail = try handle.read(upToCount: readLimit) ?? Data()
        var ending: RecordingEnding = .unknown
        var continuity: AcquisitionContinuity?
        var lostPackets: UInt32?
        var stopTrigger: String?
        // An incomplete final line remains unknown, even if its JSON parses.
        if tail.last == 10 {
            let lines = tail.split(separator: 10, omittingEmptySubsequences: false)
            if lines.count >= 2, let footer = row(Data(lines[lines.count - 2])),
               footer["type"] as? String == "end" {
                if let values = footer["continuity"] as? [String: Any],
                   let data = try? JSONSerialization.data(withJSONObject: values) {
                    continuity = try? JSONDecoder().decode(AcquisitionContinuity.self, from: data)
                }
                lostPackets = (footer["sequence_gaps"] as? NSNumber)?.uint32Value
                stopTrigger = (footer["transport"] as? [String: Any])?["stop_trigger"] as? String
                if footer["reason"] as? String == "stopped" { ending = .stopped }
                if footer["reason"] as? String == "interrupted" { ending = .interrupted }
            }
        }
        return RecordingSummary(url: url, label: name.isEmpty ? fallback.label : String(name.prefix(80)),
            date: date(header["created_utc"]) ?? fallback.date, sizeBytes: Int64(clamping: size),
            driveID: driveID, segmentIndex: index, source: source, ending: ending,
            continuity: continuity, lostPackets: lostPackets, stopTrigger: stopTrigger, verifiedProfile: verifiedProfile)
    }
}
