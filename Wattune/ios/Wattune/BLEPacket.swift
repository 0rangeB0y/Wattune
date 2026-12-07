import Foundation

enum WireError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case let .invalid(message) = self { return message }; return nil }
}

struct BLEPacket {
    static let service = "7bc01000-96ce-4cce-a5a0-8d567b11e001"
    static let data = "7bc01001-96ce-4cce-a5a0-8d567b11e001"
    static let control = "7bc01002-96ce-4cce-a5a0-8d567b11e001"
    let bytes: Data
    let kind: UInt8
    let flags: UInt8
    let stream: UInt32
    let sequence: UInt32
    let tick: UInt32
    let pid: UInt8
    var demo: Bool { flags & 1 != 0 }
    var active: Bool { flags & 2 != 0 }
    var value: Double {
        let b = Array(bytes)
        return pid == 0x0C ? Double(UInt16(b[18]) << 8 | UInt16(b[19])) / 4 : Double(b[18])
    }
    init(_ data: Data) throws {
        let b = Array(data)
        guard b.count == 20, b[0] == 0x57, b[1] == 1, [1, 2].contains(b[2]), b[3] & 0xFC == 0 else {
            throw WireError.invalid("Unsupported Bluetooth packet.")
        }
        func u32(_ offset: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[offset + $1]) << (8 * $1) }
        }
        guard u32(4) != 0, u32(12) <= 86_400_000 else { throw WireError.invalid("Invalid stream or duration.") }
        if b[2] == 1 {
            guard u32(8) > 0, b[3] & 2 == 0,
                  (b[16] == 0x0C && b[17] == 2) || (b[16] == 0x0D && b[17] == 1 && b[19] == 0) else {
                throw WireError.invalid("Unsupported measurement.")
            }
        } else if b[16...19].contains(where: { $0 != 0 }) {
            throw WireError.invalid("Invalid adapter status.")
        }
        bytes = data; kind = b[2]; flags = b[3]; stream = u32(4)
        sequence = u32(8); tick = u32(12); pid = b[16]
    }
    static func command(_ op: UInt8, stream: UInt32, sequence: UInt32 = 0) -> Data {
        var bytes: [UInt8] = [1, op]
        for value in [stream, sequence] {
            bytes += (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        return Data(bytes)
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        guard hex.count == 40 else { return nil }
        var bytes = [UInt8](); var index = hex.startIndex
        while index != hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let value = UInt8(hex[index..<end], radix: 16) else { return nil }
            bytes.append(value); index = end
        }
        self.init(bytes)
    }
}
