import Foundation

enum DriveUploadRules {
    static func verified(_ meta: [String:Any], id: String?, md5: String, size: Int64, folder: String?, sha256: String) -> Bool {
        guard let id = id, let folder = folder else { return false }
        return meta["trashed"] as? Bool != true && meta["id"] as? String == id && meta["md5Checksum"] as? String == md5 &&
            meta["size"] as? String == String(size) && (meta["parents"] as? [String])?.contains(folder) == true &&
            (meta["appProperties"] as? [String:String])?["wattuneSHA256"] == sha256
    }
    static func delay(_ attempts: Int) -> TimeInterval { min(1800, 5 * pow(2,Double(min(max(0,attempts),9)))) }
    static func resumeOffset(_ range: String?, size: Int64) throws -> Int64 {
        guard let range = range else { return 0 }
        guard range.hasPrefix("bytes=0-"), let end = Int64(range.dropFirst(8)), end >= 0, end < size else { throw WireError.invalid("Invalid upload resume position.") }
        return end + 1
    }
    static func copySuffix(_ source: URL, to destination: URL, offset: Int64) throws {
        let input = try FileHandle(forReadingFrom:source); defer { try? input.close() }
        let size = try input.seekToEnd()
        guard offset >= 0, UInt64(offset) < size else { throw WireError.invalid("Invalid local resume position.") }
        try input.seek(toOffset:UInt64(offset))
        #if os(iOS)
        let attributes: [FileAttributeKey:Any] = [.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        let attributes: [FileAttributeKey:Any] = [:]
        #endif
        guard FileManager.default.createFile(atPath:destination.path,contents:nil,attributes:attributes) else { throw WireError.invalid("Cannot prepare upload file.") }
        let output = try FileHandle(forWritingTo:destination); defer { try? output.close() }
        try output.truncate(atOffset:0)
        while let chunk = try input.read(upToCount:1048576), !chunk.isEmpty { try output.write(contentsOf:chunk) }
        try output.synchronize()
    }
}

// Keep this model in the signing-independent package. Reports from earlier
// laptops have only the four minute-based items. New plans are additive.
struct CoverageItem: Decodable, Identifiable {
    let id: String
    let label: String
    let achieved_minutes: Double
    let target_minutes: Double
    let detail: String
}
struct CoverageReport: Decodable {
    let schema: Int
    let campaign: String
    let vehicle_profile: String
    let generated_utc: String
    let accepted_recordings: Int
    let excluded_recordings: Int
    let items: [CoverageItem]
    let review_notes: [String]
    let plan: CoveragePlan?

    static func validated(_ data: Data) throws -> CoverageReport {
        guard data.count <= 262144 else { throw WireError.invalid("Coverage report too large.") }
        let r = try JSONDecoder().decode(Self.self, from: data)
        guard r.schema == 1, r.campaign == "unitronic-baseline-v1", r.vehicle_profile == "jetta-gli",
              r.accepted_recordings >= 0, r.excluded_recordings >= 0,
              r.items.count <= 20, Set(r.items.map(\.id)).count == r.items.count,
              r.items.allSatisfy({ (0...1e9).contains($0.achieved_minutes) && (0...1e9).contains($0.target_minutes) }),
              r.plan?.valid != false else { throw WireError.invalid("Coverage profile or values are invalid.") }
        return r
    }

    var groups: [CoverageGroup] {
        if let plan = plan { return plan.groups }
        return [CoverageGroup(id: "normal", label: "Everyday driving", rows: items.map {
            CoverageMetric(id: $0.id, label: $0.label, unit: "seconds", value: $0.achieved_minutes * 60,
                           goal: $0.target_minutes > 0 ? $0.target_minutes * 60 : nil, detail: $0.detail)
        })]
    }
}

struct CoveragePlan: Decodable {
    let version: Int
    let groups: [CoverageGroup]
    let matrix_ms: [Int]
    let rpm_edges: [Int]
    let map_edges: [Int]
    var valid: Bool {
        guard version == 1, (1...8).contains(groups.count),
              Set(groups.map(\.id)).count == groups.count,
              rpm_edges == [1500,2500,3500,4500,5500], map_edges == [80,120,160,200],
              matrix_ms.count == 30, matrix_ms.allSatisfy({ $0 >= 0 && $0 <= 1_000_000_000_000_000 }) else { return false }
        let rows = groups.flatMap(\.rows)
        return Set(rows.map(\.id)).count == rows.count &&
            groups.allSatisfy { (1...24).contains($0.rows.count) } && rows.allSatisfy { row in
                guard ["seconds","count","hz"].contains(row.unit), (0...1e12).contains(row.value) else { return false }
                if row.unit == "count" && row.value.rounded() != row.value { return false }
                if let goal = row.goal { return goal > 0 && goal <= 1e12 && row.unit != "hz" }
                return true
            }
    }
}
struct CoverageGroup: Decodable, Identifiable {
    let id: String
    let label: String
    let rows: [CoverageMetric]
    var goals: [CoverageMetric] { rows.filter { $0.goal != nil } }
    var collected: Int { goals.filter(\.met).count }
    var icon: String {
        switch id {
        case "temperature": return "thermometer.medium"
        case "changes": return "arrow.up.arrow.down"
        case "signals": return "waveform.path.ecg"
        case "health": return "stethoscope"
        default: return "car"
        }
    }
}
struct CoverageMetric: Decodable, Identifiable {
    let id: String
    let label: String
    let unit: String
    let value: Double
    let goal: Double?
    let detail: String
    var met: Bool { goal.map { value >= $0 } ?? false }
    func display(_ raw: Double) -> String {
        if unit == "hz" { return String(format: "%.1f Hz",raw) }
        if unit == "count" { return String(Int(raw)) }
        if raw > 0 && raw < 1 { return "<1s" }
        if raw < 60 && raw != raw.rounded() { return String(format: "%.1fs",raw) }
        let seconds = Int(raw.rounded(.down))
        if seconds < 60 { return "\(seconds)s" }
        return seconds % 60 == 0 ? "\(seconds / 60)m" : "\(seconds / 60)m \(seconds % 60)s"
    }
}
