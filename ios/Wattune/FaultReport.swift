import Foundation

struct FaultReport: Codable {
    struct Module: Codable { let name: String; let state: Int }
    struct Code: Codable {
        let module: Int; let raw: UInt32; let status: Int; let mask: Int; let kind: Int
        var active: Bool { kind == 0 && status & mask & 1 != 0 }
        var identifier: String {
            if kind == 0 { return String(format: "VW %06X", raw) }
            let letter = ["P", "C", "B", "U"][Int((raw >> 14) & 3)]
            return letter + String(format: "%04X", raw & 0x3fff)
        }
        var stateLabel: String {
            if kind != 0 { return ["", "Stored emissions", "Pending emissions", "Permanent emissions"][min(kind, 3)] }
            var flags = [String]()
            if active { flags.append("Test failed") }
            if status & mask & 4 != 0 { flags.append("Pending") }
            if status & mask & 8 != 0 { flags.append("Confirmed") }
            if status & mask & 0x80 != 0 { flags.append("Warning requested") }
            if flags.isEmpty { flags.append("Failure recorded in cycle/history") }
            return flags.joined(separator: " · ")
        }
        var reference: String? {
            guard kind == 0 else { return nil }
            switch (module, raw) {
            case (11, 0x030039): return "Reference match: B122D29 — central-locking switch, implausible signal."
            case (11, 0x03002A): return "Reference match: B122B12 — central-locking motor, short to positive."
            case (11, 0x03002B): return "Reference match: B122B11 — central-locking motor, short to ground."
            case (19, 0x00010B), (19, 0x000317): return "Reference match: C110300 — distance-regulation sensor incorrectly positioned."
            case (6, 0x03040C): return "Reference match: B126301 — fuel-tank flap control circuit, electrical failure."
            default: return nil
            }
        }
        var referenceURL: URL? {
            guard reference != nil else { return nil }
            let url: String
            switch module {
            case 11: url = "https://vagcode.info/en/components/9525832ef429a94e48a221af28e61118.html"
            case 19: url = "https://forums.ross-tech.com/index.php?threads/37861/"
            default: url = "https://forums.ross-tech.com/index.php?threads/29355/"
            }
            return URL(string: url)
        }
    }
    let finished: Bool; let truncated: Bool; let mil: Int; let obd: [Int]
    let modules: [Module]; let codes: [Code]
    var readModules: Int { modules.filter { $0.state == 1 }.count }
    var activeCount: Int { codes.filter(\.active).count }
    static func validated(_ data: Data) throws -> FaultReport {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.modules.count == 27, value.codes.count <= 256, value.obd.count == 3,
              (-1...1).contains(value.mil), value.obd.allSatisfy({ (0...3).contains($0) }), value.modules.allSatisfy({ (0...3).contains($0.state) }),
              value.codes.allSatisfy({ (0..<27).contains($0.module) && (0...3).contains($0.kind) && (0...255).contains($0.status) && (0...255).contains($0.mask) && $0.raw <= ($0.kind == 0 ? 0xffffff : 0xffff) }) else {
            throw NSError(domain: "WattuneFaults", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid fault report; results were not accepted."])
        }
        return value
    }
    static var savedURL: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Wattune-latest-fault-scan.json") }
    static func saved() -> FaultReport? { guard let data = try? Data(contentsOf: savedURL) else { return nil }; return try? validated(data) }
}
