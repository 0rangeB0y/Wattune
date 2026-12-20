import Foundation

// File capacity is independent of the adapter's 2048-reading transport buffer.
// One MiB is reserved for STOP latency, buffered readings and the durable footer.
struct RollingRecordingPolicy {
    static let capacity: UInt64 = 64 * 1024 * 1024
    static let stopAt: UInt64 = capacity - 1024 * 1024
    private var stoppedSince: UInt32?
    private var previousSpeedTick: UInt32?
    mutating func observeSpeed(_ speed: Double, tick: UInt32) {
        if let previous = previousSpeedTick, tick <= previous { return }
        if let previous = previousSpeedTick, tick - previous > 1000 { stoppedSince = nil }
        previousSpeedTick = tick
        if speed == 0 { if stoppedSince == nil { stoppedSince = tick } }
        else { stoppedSince = nil }
    }
    func shouldRoll(bytes: UInt64, tick: UInt32) -> Bool {
        if bytes >= Self.stopAt { return true }
        guard bytes >= Self.capacity / 10, let start = stoppedSince,
              let recent = previousSpeedTick, tick >= recent, tick - recent <= 1000,
              recent >= start else { return false }
        return recent - start >= 3000
    }
}

// A stopped car can keep sending zero RPM over VW diagnostics for several
// seconds after standard OBD stops. Require both that transition and subsequent
// ECU silence while BLE status continues. All times use the adapter clock.
struct ParkedShutdown {
    private var stoppedSince: UInt32?
    private var lastSpeed: UInt32?
    private var running: UInt32?
    private var zeroSince: UInt32?
    private var lastZero: UInt32?

    private mutating func cancelZero() {
        zeroSince = nil
        lastZero = nil
    }

    mutating func observe(id: UInt8, value: Double, tick: UInt32) {
        switch id {
        case 2:
            if value != 0 {
                stoppedSince = nil
                cancelZero()
            } else if stoppedSince == nil || lastSpeed.map({ tick &- $0 > 1000 }) == true {
                stoppedSince = tick
            }
            lastSpeed = tick
        case 1, 23:
            if value > 0 {
                cancelZero()
                if value >= 500 { running = tick }
            } else if id == 23 && value == 0 {
                if let last = lastZero, tick &- last > 1000 { cancelZero() }
                if zeroSince == nil {
                    guard let since = stoppedSince, let speed = lastSpeed,
                          speed &- since >= 1000, tick &- speed <= 2000,
                          let run = running, tick &- run <= 2500 else { return }
                    zeroSince = tick
                }
                lastZero = tick
            }
        default: break
        }
    }

    // This shorter window is only enough to preserve a file as interrupted.
    func parkedAtDisconnect(lastSample: UInt32) -> Bool {
        guard let start = zeroSince, let end = lastZero,
              end >= start, end - start >= 500,
              lastSample >= end, lastSample - end <= 1500 else { return false }
        return true
    }

    func shouldStop(at tick: UInt32, lastSample: UInt32, caughtUp: Bool) -> Bool {
        guard caughtUp, let start = zeroSince, let end = lastZero,
              end >= start, end - start >= 3000,
              lastSample >= end, lastSample - end <= 1500,
              tick >= lastSample else { return false }
        return (3000...45000).contains(tick - lastSample)
    }
}

struct ChannelGaps: Codable, Sendable {
    private var last: UInt32?
    private(set) var overOneSecond = 0
    private(set) var longestMs: UInt32 = 0
    mutating func observe(_ tick: UInt32) {
        if let previous = last {
            guard tick >= previous else { return }
            let gap = tick - previous
            longestMs = max(longestMs, gap)
            if gap > 1000 { overOneSecond += 1 }
        }
        last = tick
    }
    var summary: String {
        guard longestMs > 0 else { return "Insufficient data" }
        return String(format: "%d over 1 s · max %.2f s", overOneSecond, Double(longestMs) / 1000)
    }
}

// Only newly accepted readings advance this clock. BLE retransmission and
// delayed delivery do not create acquisition gaps. No speed data means unknown.
struct AcquisitionContinuity: Codable, Sendable {
    private(set) var rpm: ChannelGaps?
    private(set) var boost: ChannelGaps?
    private(set) var lambda: ChannelGaps?
    private(set) var rail: ChannelGaps?
    mutating func observe(id: UInt8, tick: UInt32) {
        switch id {
        case 2: speed(at: tick)
        case 1: if rpm == nil { rpm = ChannelGaps() }; rpm?.observe(tick)
        case 31: if boost == nil { boost = ChannelGaps() }; boost?.observe(tick)
        case 39: if lambda == nil { lambda = ChannelGaps() }; lambda?.observe(tick)
        case 41: if rail == nil { rail = ChannelGaps() }; rail?.observe(tick)
        default: break
        }
    }
    private(set) var lastSpeed: UInt32?
    private(set) var speedGaps = 0
    private(set) var longestSpeedMs: UInt32 = 0
    private(set) var speedSamples = 0
    private(set) var reduced = false

    mutating func speed(at tick: UInt32) {
        if let last = lastSpeed {
            guard tick >= last else { return }
            let delta = tick - last
            if delta > 1000 { speedGaps += 1 }
            longestSpeedMs = max(longestSpeedMs, delta)
        }
        speedSamples += 1
        lastSpeed = tick
    }
    mutating func status(throttled: Bool) { reduced = reduced || throttled }
    var summary: String {
        guard speedSamples > 1 else { return "Insufficient speed data" }
        return String(format: "%d over 1 s · longest %.2f s", speedGaps, Double(longestSpeedMs) / 1000)
    }
}

struct RecordingIdentity {
    let driveID: String
    let label: String
    let segment: Int
    let continuous: Bool
    let simulationRate: UInt32?
    init(header: [String: Any]) {
        driveID = (header["drive_id"] as? String).flatMap(UUID.init(uuidString:))?.uuidString ?? UUID().uuidString
        label = String((header["label"] as? String ?? "Phone drive").prefix(80))
        segment = min(1_000_000, max(1, header["segment_index"] as? Int ?? 1))
        continuous = header["continuous"] as? Bool ?? false
        let rate = (header["simulation_rate"] as? NSNumber)?.uint32Value
        simulationRate = rate == 200 || rate == 400 ? rate : nil
    }
}

// Bluetooth subscription alone is not evidence that the adapter is responding.
struct AdapterProgress {
    enum Problem: Equatable { case noStatus, statusLost, startUnconfirmed, stopUnconfirmed }
    var subscribedAt: Double?
    var lastStatusAt: Double?
    var startAt: Double?
    var stopAt: Double?
    mutating func subscribed(at now: Double) { subscribedAt = now; lastStatusAt = nil }
    mutating func status(at now: Double, matchingRecording: Bool, recordingActive: Bool = true) {
        lastStatusAt = now
        if matchingRecording { startAt = nil }
        if matchingRecording && !recordingActive { stopAt = nil }
    }
    mutating func finished() { startAt = nil; stopAt = nil }
    func fresh(at now: Double) -> Bool { lastStatusAt.map { now - $0 < 5 } ?? false }
    func problem(at now: Double) -> Problem? {
        if let stopAt = stopAt, now - stopAt >= 15 { return .stopUnconfirmed }
        if let startAt = startAt, now - startAt >= 10 { return .startUnconfirmed }
        if let lastStatusAt = lastStatusAt { return now - lastStatusAt >= 10 ? .statusLost : nil }
        if let subscribedAt = subscribedAt, now - subscribedAt >= 10 { return .noStatus }
        return nil
    }
}

// A recording-capable profile requires a supported ECU plan. A name saved
// for a newly encountered car can never enable a plan on its own.
enum VehicleProfile: String, Sendable {
    case gli = "jetta-gli"
    var name: String { "Jetta GLI" }
    var detail: String { "2019 · Manual · Unitronic baseline" }
    var campaign: String { "unitronic-baseline-v1" }
}

// The separate A0 key makes this identifier specific to one adapter. It
// belongs in local preferences only, never in a recording or Drive report.
struct CarIdentity: Identifiable, Equatable, Sendable {
    let id: String
    init?(token: Data) {
        guard token.count == 12, token.contains(where: { $0 != 0 }) else { return nil }
        id = token.hex
    }
}

struct SavedCars {
    private static let key = "Wattune.localCarNames.v1"
    private let defaults: UserDefaults
    private(set) var names: [String: String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        names = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }
    func name(for car: CarIdentity) -> String? { names[car.id] }
    func nameError(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Enter a car name." }
        if name.count > 50 { return "Use up to 50 characters." }
        if name.localizedCaseInsensitiveCompare(VehicleProfile.gli.name) == .orderedSame ||
            names.values.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            return "That name is already in use. Pick a different name."
        }
        return nil
    }
    @discardableResult mutating func add(_ car: CarIdentity, name: String) -> Bool {
        guard names[car.id] == nil, nameError(name) == nil else { return false }
        names[car.id] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(names, forKey: Self.key)
        return true
    }
    mutating func forget(_ car: CarIdentity) {
        names.removeValue(forKey: car.id)
        defaults.set(names, forKey: Self.key)
    }
}

enum VINState: Equatable {
    case other(CarIdentity)
    var otherCar: CarIdentity? {
        if case .other(let car) = self { return car }
        return nil
    }
    case unchecked, checking, matched(VehicleProfile), unknown, invalid, unavailable, busy, unconfigured, timeout
    var profile: VehicleProfile? {
        if case .matched(let car) = self { return car }
        return nil
    }
    var detail: String {
        switch self {
        case .unchecked: return "Connect the A0 with the ignition on to identify your car."
        case .checking: return "Reading VIN from the engine computer…"
        case .matched(let car): return "VIN verified · " + car.detail
        case .other: return "New VIN detected. Save a profile to recognize this car next time."
        case .unknown: return "Update the A0 firmware to save this unfamiliar car."
        case .invalid: return "Incomplete or invalid VIN. Check the connection and retry."
        case .unavailable: return "No VIN response. Check the ignition and the A0 connection."
        case .busy: return "The adapter is busy. Finish other diagnostics and retry."
        case .unconfigured: return "This adapter has no enrolled car. Install the configured A0 firmware."
        case .timeout: return "VIN check timed out. Retry or update the A0 firmware."
        }
    }
}

struct VINRequest {
    enum Purpose: UInt8 { case preview = 0, recording = 1, scan = 2 }
    let purpose: Purpose
    let nonce: UInt32
    var command: ControlCommand { ControlCommand(op: 10, stream: nonce, sequence: UInt32(purpose.rawValue)) }
    func result(_ data: Data) -> VINState? {
        let b = Array(data)
        guard (b.count == 8 || b.count == 20), b[0] == 0x57, b[1] == 5, b[2] == purpose.rawValue,
              nonce != 0, Array(b[4..<8]) == Array(command.bytes[2..<6]) else { return nil }
        if b.count == 20 {
            guard b[3] == 2, let car = CarIdentity(token: Data(b[8...])) else { return .invalid }
            return .other(car)
        }
        switch b[3] {
        case 1: return .matched(.gli)
        case 2: return .unknown
        case 3: return .invalid
        case 4: return .unavailable
        case 5: return .busy
        case 6: return .unconfigured
        default: return .invalid
        }
    }
    static func verifiedProfile(header: [String: Any], stream: UInt32, simulated: Bool) -> VehicleProfile? {
        guard !simulated, stream != 0, (header["stream_id"] as? UInt32) == stream,
              (header["simulation_rate"] as? Int) == 0,
              let text = header["vin_check"] as? String, text.utf8.count == 16,
              let receipt = Data(hex: text, byteCount: 8),
              let car = VINRequest(purpose: .recording, nonce: stream).result(receipt)?.profile,
              header["vehicle_profile"] as? String == car.rawValue else { return nil }
        return car
    }
}

struct ControlCommand: Equatable {
    let op: UInt8
    let stream: UInt32
    var sequence: UInt32 = 0
    var version: UInt8 = 2
    var bytes: Data { BLEPacket.command(op, stream: stream, sequence: sequence, version: version) }
}

// Exactly one CoreBluetooth write-with-response at a time. A cumulative ACK
// replaces an older waiting ACK; Stop never sits behind an ACK backlog.
struct ControlOutbox {
    private var commands = [ControlCommand]()
    private var acknowledgement: ControlCommand?
    private(set) var inFlight: ControlCommand?
    var pendingCount: Int { commands.count + (acknowledgement == nil ? 0 : 1) }
    mutating func reset() { commands = []; acknowledgement = nil; inFlight = nil }
    @discardableResult mutating func enqueue(_ command: ControlCommand) -> Bool {
        if command.op == 4 {
            if let sent = inFlight, sent.op == 4, sent.stream == command.stream,
               sent.version == command.version, sent.sequence >= command.sequence { return true }
            if let waiting = acknowledgement, waiting.stream == command.stream,
               waiting.version == command.version, waiting.sequence >= command.sequence { return true }
            acknowledgement = command
            return true
        }
        if inFlight == command || commands.contains(command) { return true }
        guard commands.count < 8 else { return false }
        if command.op == 5 {
            if acknowledgement?.stream == command.stream { acknowledgement = nil }
            commands.removeAll { $0.stream == command.stream && [1, 2, 6].contains($0.op) }
        }
        if command.op == 2 {
            // Preserve an unsent START -> STOP pair; never start after stopping.
            let afterStart = commands.lastIndex { $0.stream == command.stream && ($0.op == 1 || $0.op == 6) }.map { $0 + 1 } ?? 0
            commands.insert(command, at: afterStart)
        } else if command.op == 5 { commands.insert(command, at: 0) }
        else { commands.append(command) }
        return true
    }
    mutating func next() -> ControlCommand? {
        guard inFlight == nil else { return nil }
        if let command = commands.first, command.op == 1 || command.op == 6 || command.op == 10,
           let ack = acknowledgement, ack.stream != command.stream {
            // The previous stream's final ACK must clear its adapter buffer
            // before a new START can succeed.
            inFlight = ack; acknowledgement = nil
        } else if !commands.isEmpty { inFlight = commands.removeFirst() }
        else { inFlight = acknowledgement; acknowledgement = nil }
        return inFlight
    }
    @discardableResult mutating func completed() -> ControlCommand? {
        let result = inFlight; inFlight = nil; return result
    }
}

enum WireError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case let .invalid(message) = self { return message }; return nil }
}
struct BLEPacket {
    private struct BitReader {
        let bytes: [UInt8]
        var at: Int
        mutating func get(_ width: Int) throws -> UInt32 {
            guard width >= 0, width <= 32, at + width <= bytes.count * 8 else { throw WireError.invalid("Truncated ordered readings.") }
            var value: UInt32 = 0
            for _ in 0..<width { value = value << 1 | UInt32((bytes[at / 8] >> (7 - at % 8)) & 1); at += 1 }
            return value
        }
        mutating func finish() throws {
            guard (at + 7) / 8 == bytes.count else { throw WireError.invalid("Trailing ordered data.") }
            while at < bytes.count * 8 { guard try get(1) == 0 else { throw WireError.invalid("Nonzero ordered padding.") } }
        }
    }
    private static func orderedNotification(_ data: Data) throws -> [BLEPacket] {
        let b = Array(data)
        guard b.count >= 20, b.count <= 182, b[0] == 0x57, b[1] == 4, b[2] & ~UInt8(1) == 0,
              b[3] > 0, b[3] <= 16 else { throw WireError.invalid("Invalid ordered header.") }
        func u32(_ at: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[at + $1]) << ($1 * 8) } }
        let stream = u32(4), sequence = u32(8), tick = u32(12), count = Int(b[3])
        let mode = Int((b[16] >> 5) & 3), timeBits = Int(b[16] & 31), permuted = b[16] & 128 != 0
        guard stream != 0, sequence != 0, UInt64(sequence) + UInt64(count) - 1 <= UInt64(UInt32.max),
              tick <= 86_400_000, mode != 3, timeBits <= 16 else { throw WireError.invalid("Invalid ordered stream or coding mode.") }
        // 128 stable slots in eight banks of sixteen; no identifier per reading.
        var at = 18, channels = [UInt8]()
        for bank in 0..<8 where b[17] & (UInt8(1) << bank) != 0 {
            guard at + 2 <= b.count else { throw WireError.invalid("Truncated presence bitmap.") }
            let mask = UInt16(b[at]) | UInt16(b[at + 1]) << 8; at += 2
            guard mask != 0 else { throw WireError.invalid("Empty channel bank.") }
            for slot in 0..<16 where mask & (UInt16(1) << slot) != 0 { channels.append(UInt8(bank * 16 + slot + 1)) }
        }
        guard channels.count == count else { throw WireError.invalid("Channel count does not match presence bitmap.") }
        var nativeWidths = Set<Int>()
        for channel in channels {
            guard let definition = MeasurementDefinition.byID[channel], (1...4).contains(definition.width) else { throw WireError.invalid("Unknown ordered channel layout. Update Wattune.") }
            nativeWidths.insert(definition.width)
        }
        var reader = BitReader(bytes: b, at: at * 8)
        var widths = [Int](repeating: 0, count: 5), bases = [UInt32](repeating: 0, count: 5)
        for native in nativeWidths.sorted() {
            widths[native] = mode == 0 ? native * 8 : Int(try reader.get(6))
            guard widths[native] <= native * 8 else { throw WireError.invalid("Invalid ordered value width.") }
            if mode == 2 { bases[native] = try reader.get(native * 8) }
        }
        let positionBits = 32 - UInt32(count - 1).leadingZeroBitCount
        var result = [BLEPacket?](repeating: nil, count: count)
        for (slot, channel) in channels.enumerated() {
            let position = permuted ? Int(try reader.get(positionBits)) : slot
            guard position < count, result[position] == nil else { throw WireError.invalid("Invalid acquisition order.") }
            let delta: UInt32
            if position == 0 { delta = 0 } else { delta = try reader.get(timeBits) }
            let native = MeasurementDefinition.byID[channel]!.width
            let value = UInt64(bases[native]) + UInt64(try reader.get(widths[native]))
            guard value < (UInt64(1) << (native * 8)), UInt64(tick) + UInt64(delta) <= 86_400_000 else { throw WireError.invalid("Ordered value or timestamp overflow.") }
            var raw: [UInt8] = [0x57, 2, channel, b[2]]
            for number in [stream, sequence + UInt32(position), tick + delta] {
                raw += (0..<4).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) }
            }
            raw += (0..<native).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
            raw += [UInt8](repeating: 0, count: 4 - native)
            result[position] = try BLEPacket(Data(raw))
        }
        try reader.finish()
        let packets = result.compactMap { $0 }
        guard packets.count == count else { throw WireError.invalid("Missing ordered reading.") }
        for index in 1..<count where packets[index].tick < packets[index - 1].tick { throw WireError.invalid("Ordered timestamps moved backwards.") }
        return packets
    }
    static let service = "7bc01000-96ce-4cce-a5a0-8d567b11e001"
    static let data = "7bc01001-96ce-4cce-a5a0-8d567b11e001"
    static let control = "7bc01002-96ce-4cce-a5a0-8d567b11e001"
    // Envelope 3 losslessly expands to the same v2 packets already used by the
    // journal/importer. No previous notification is needed to decode a frame.
    static func notification(_ data: Data) throws -> [BLEPacket] {
        let b = Array(data)
        guard b.count >= 2 else { throw WireError.invalid("Truncated Bluetooth notification.") }
        if b[1] == 4 { return try orderedNotification(data) }
        if b[1] != 3 { return [try BLEPacket(data)] }
        guard b.count >= 20, b.count <= 128, b[0] == 0x57, b[2] & ~UInt8(1) == 0,
              b[3] > 0, b[3] <= 16 else { throw WireError.invalid("Invalid packed reading header.") }
        func u32(_ at: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[at + $1]) << ($1 * 8) } }
        let stream = u32(4), first = u32(8), tick = u32(12)
        guard stream != 0, first != 0, UInt64(first) + UInt64(b[3]) - 1 <= UInt64(UInt32.max),
              tick <= 86_400_000 else { throw WireError.invalid("Invalid packed stream or time.") }
        var at = 16, previousDelta: UInt32 = 0
        var packets = [BLEPacket]()
        for index in 0..<Int(b[3]) {
            guard at + 3 <= b.count, let definition = MeasurementDefinition.byID[b[at]] else {
                throw WireError.invalid("Invalid packed measurement.")
            }
            let channel = b[at], delta = UInt32(b[at + 1]) | UInt32(b[at + 2]) << 8
            at += 3
            guard at + definition.width <= b.count, (index != 0 || delta == 0),
                  delta >= previousDelta, UInt64(tick) + UInt64(delta) <= 86_400_000 else {
                throw WireError.invalid("Invalid packed timestamp or value length.")
            }
            var raw: [UInt8] = [0x57, 2, channel, b[2]]
            for value in [stream, first + UInt32(index), tick + delta] {
                raw += (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
            }
            raw += b[at..<(at + definition.width)]
            raw += [UInt8](repeating: 0, count: 4 - definition.width)
            packets.append(try BLEPacket(Data(raw)))
            at += definition.width; previousDelta = delta
        }
        guard at == b.count else { throw WireError.invalid("Unexpected trailing packed data.") }
        return packets
    }
    let bytes: Data
    let version: UInt8
    let kind: UInt8
    let flags: UInt8
    let stream: UInt32
    let sequence: UInt32
    let tick: UInt32
    let pid: UInt8
    var demo: Bool { flags & 1 != 0 }
    var active: Bool { flags & 2 != 0 }
    var throttled: Bool { flags & 4 != 0 }
    var identity: UInt8 { version == 2 && kind == 2 ? bytes[16] : 0 }
    var buffered: Int { version == 2 && kind == 2 ? Int(bytes[17]) | Int(bytes[18]) << 8 : 0 }
    var readErrors: Int { version == 2 && kind == 2 ? Int(bytes[19]) : 0 }
    var definition: MeasurementDefinition? {
        guard kind == 1 else { return nil }
        let id: UInt8 = version == 1 ? (pid == 12 ? 1 : 2) : pid
        return MeasurementDefinition.byID[id]
    }
    var value: Double {
        guard let definition = definition else { return 0 }
        let offset = version == 1 ? 18 : 16
        return definition.decode(Array(bytes[offset..<(offset + definition.width)]))
    }
    init(_ data: Data) throws {
        let b = Array(data)
        guard b.count == 20, b[0] == 0x57, [1,2].contains(b[1]), b[3] & (b[1] == 1 ? 0xFC : 0xF8) == 0 else {
            throw WireError.invalid("Unsupported Bluetooth packet.")
        }
        func u32(_ offset: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[offset + $1]) << (8 * $1) } }
        guard u32(4) != 0, u32(12) <= 86_400_000 else { throw WireError.invalid("Invalid stream or duration.") }
        let sample = b[1] == 1 ? b[2] == 1 : b[2] != 0
        if b[1] == 1 {
            guard [1,2].contains(b[2]) else { throw WireError.invalid("Unknown packet kind.") }
            if sample {
                guard u32(8) > 0, b[3] & 2 == 0,
                      (b[16] == 12 && b[17] == 2) || (b[16] == 13 && b[17] == 1 && b[19] == 0) else { throw WireError.invalid("Unsupported legacy measurement.") }
            } else if b[16...19].contains(where: { $0 != 0 }) { throw WireError.invalid("Invalid legacy status.") }
        } else if sample {
            guard u32(8) > 0, b[3] & 6 == 0, let definition = MeasurementDefinition.byID[b[2]],
                  b[(16 + definition.width)..<20].allSatisfy({ $0 == 0 }),
                  definition.decode(Array(b[16..<(16 + definition.width)])).isFinite else { throw WireError.invalid("Unsupported measurement or value.") }
        } else {
            guard b[16] <= 4, (Int(b[17]) | (Int(b[18]) << 8)) <= 2048 else { throw WireError.invalid("Invalid adapter health status.") }
        }
        bytes = data; version = b[1]; kind = sample ? 1 : 2; flags = b[3]
        stream = u32(4); sequence = u32(8); tick = u32(12); pid = b[1] == 1 ? b[16] : b[2]
    }
    static func command(_ op: UInt8, stream: UInt32, sequence: UInt32 = 0, version: UInt8 = 2) -> Data {
        var bytes: [UInt8] = [version, op]
        for value in [stream, sequence] { bytes += (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        return Data(bytes)
    }
}

extension Data {
    var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        var result = [UInt8](); result.reserveCapacity(count * 2)
        for byte in self { result.append(digits[Int(byte >> 4)]); result.append(digits[Int(byte & 15)]) }
        return String(decoding: result, as: UTF8.self)
    }
    init?(hex: String, byteCount: Int = 20) {
        guard hex.utf8.count == byteCount * 2, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var bytes = [UInt8](); var index = hex.startIndex
        while index != hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let value = UInt8(hex[index..<end], radix: 16) else { return nil }
            bytes.append(value); index = end
        }
        self.init(bytes)
    }
}


// Frozen v2 catalog; IDs must not be renumbered when adding channels.
struct MeasurementDefinition: Identifiable {
    let id: UInt8
    let key: String
    let label: String
    let unit: String
    let width: Int
    let factor: Double
    let offset: Double
    let format: String
    let period: Double
    let quality: String
    let note: String
    func decode(_ raw: [UInt8]) -> Double {
        let bits = raw.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        if format == "float" { return Double(Float(bitPattern: bits)) }
        if format == "faults" { return Double(raw[0] & 127) }
        let value = format == "int" ? Double(Int16(bitPattern: UInt16(truncatingIfNeeded: bits))) : Double(bits)
        return value * factor + offset
    }
    static let all: [MeasurementDefinition] = [
        .init(id: 1, key: "rpm", label: "Engine speed", unit: "rpm", width: 2, factor: 0.25, offset: 0.0, format: "uint", period: 0.05, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 2, key: "speed", label: "Vehicle speed", unit: "km/h", width: 1, factor: 1.0, offset: 0.0, format: "uint", period: 0.05, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 3, key: "load", label: "Engine load", unit: "%", width: 1, factor: 0.39215686274509803, offset: 0.0, format: "uint", period: 1.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 4, key: "throttle", label: "Absolute throttle", unit: "%", width: 1, factor: 0.39215686274509803, offset: 0.0, format: "uint", period: 1.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 5, key: "map", label: "Manifold absolute pressure", unit: "kPa", width: 1, factor: 1.0, offset: 0.0, format: "uint", period: 1.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 6, key: "coolant", label: "Coolant temperature", unit: "C", width: 1, factor: 1.0, offset: -40.0, format: "uint", period: 2.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 7, key: "intake", label: "Intake air temperature", unit: "C", width: 1, factor: 1.0, offset: -40.0, format: "uint", period: 2.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 8, key: "voltage", label: "ECU supply voltage", unit: "V", width: 2, factor: 0.001, offset: 0.0, format: "uint", period: 2.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 9, key: "ambient", label: "Ambient air temperature", unit: "C", width: 1, factor: 1.0, offset: -40.0, format: "uint", period: 5.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 10, key: "baro", label: "Barometric pressure", unit: "kPa", width: 1, factor: 1.0, offset: 0.0, format: "uint", period: 5.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 11, key: "fuel", label: "Fuel level", unit: "%", width: 1, factor: 0.39215686274509803, offset: 0.0, format: "uint", period: 5.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 12, key: "short_trim", label: "Short-term fuel trim", unit: "%", width: 1, factor: 0.78125, offset: -100.0, format: "uint", period: 2.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 13, key: "long_trim", label: "Long-term fuel trim", unit: "%", width: 1, factor: 0.78125, offset: -100.0, format: "uint", period: 5.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 14, key: "timing", label: "Ignition timing advance", unit: "degrees", width: 1, factor: 0.5, offset: -64.0, format: "uint", period: 2.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 15, key: "oil", label: "Engine oil temperature", unit: "C", width: 1, factor: 1.0, offset: -40.0, format: "uint", period: 5.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 16, key: "faults", label: "Emissions fault status", unit: "count", width: 4, factor: 1.0, offset: 0.0, format: "faults", period: 10.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 17, key: "throttle_command", label: "Commanded throttle actuator", unit: "%", width: 1, factor: 0.39215686274509803, offset: 0.0, format: "uint", period: 1.0, quality: "command", note: "Commanded throttle actuator. Normalization may differ from the absolute-throttle sensor PID."),
        .init(id: 18, key: "throttle_relative", label: "Relative throttle position", unit: "%", width: 1, factor: 0.39215686274509803, offset: 0.0, format: "uint", period: 1.0, quality: "standard-defined", note: "Standard OBD definition; sensor accuracy is not independently verified."),
        .init(id: 19, key: "absolute_load", label: "Absolute engine load", unit: "%", width: 2, factor: 0.39215686274509803, offset: 0.0, format: "uint", period: 1.0, quality: "calculated", note: "Standard absolute engine load, which can exceed 100%; not the ECU's cylinder-filling measurement."),
        .init(id: 20, key: "catalyst_temperature", label: "Catalyst temperature bank 1 sensor 1", unit: "C", width: 2, factor: 0.1, offset: -40.0, format: "uint", period: 3.0, quality: "sensor-status-unverified", note: "ECU catalyst temperature; measured versus modelled source unverified. Not a confirmed pre-turbine exhaust temperature."),
        .init(id: 21, key: "torque_percent", label: "Standard ECU torque percentage", unit: "%", width: 1, factor: 1.0, offset: -125.0, format: "uint", period: 2.0, quality: "modelled", note: "Standard ECU torque percentage relative to reference torque; not measured wheel torque."),
        .init(id: 22, key: "torque_reference", label: "Engine reference torque", unit: "Nm", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 10.0, quality: "reference", note: "Fixed ECU reference for the standard torque percentage, not live output or a verified tuned torque limit."),
        .init(id: 23, key: "vw_engine_speed", label: "Engine speed (VW)", unit: "rpm", width: 2, factor: 0.25, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 24, key: "vw_pedal", label: "Accelerator pedal", unit: "%", width: 2, factor: 0.09765625, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 25, key: "vw_throttle", label: "Throttle position (VW)", unit: "%", width: 2, factor: 0.1, offset: 0.0, format: "int", period: 0.1, quality: "community-defined", note: "VW throttle reference. Its normalization can differ from generic absolute/relative throttle; do not subtract unlike scales."),
        .init(id: 26, key: "vw_injection_time", label: "Direct injection pulse width", unit: "ms", width: 2, factor: 0.004, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "Direct-injection pulse width; not necessarily total duration of all injections in a cycle or injector duty cycle."),
        .init(id: 27, key: "vw_lpfp_duty", label: "Low-pressure pump duty command", unit: "%", width: 2, factor: 0.01, offset: 0.0, format: "uint", period: 1.0, quality: "command", note: "ECU pump duty command; does not prove delivered pressure or flow."),
        .init(id: 28, key: "vw_hpfp_volume", label: "High-pressure pump effective volume", unit: "%", width: 2, factor: 0.01, offset: 0.0, format: "uint", period: 1.0, quality: "community-defined", note: "ECU effective pump volume metric; not a measured fuel flow or simple pump duty cycle."),
        .init(id: 29, key: "vw_ignition_average", label: "Average ignition timing (VW)", unit: "degrees", width: 2, factor: 0.01, offset: 0.0, format: "int", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 30, key: "vw_gear_code", label: "Gear state (unmapped code)", unit: "code", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 1.0, quality: "unmapped", note: "Raw gear code only. Sources disagree between raw and raw+1; no gear number is inferred."),
        .init(id: 31, key: "vw_boost_actual", label: "Charge pressure actual", unit: "kPa abs", width: 2, factor: 0.1, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 32, key: "vw_boost_target", label: "Charge pressure target", unit: "kPa abs", width: 2, factor: 0.1, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 33, key: "vw_manifold_actual", label: "Manifold pressure actual", unit: "kPa abs", width: 2, factor: 0.1, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 34, key: "vw_manifold_target", label: "Manifold pressure target", unit: "kPa abs", width: 2, factor: 0.1, offset: 0.0, format: "uint", period: 1.0, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 35, key: "vw_knock_1", label: "Knock correction · cylinder 1", unit: "degrees", width: 2, factor: 0.01, offset: 0.0, format: "int", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 36, key: "vw_knock_2", label: "Knock correction · cylinder 2", unit: "degrees", width: 2, factor: 0.01, offset: 0.0, format: "int", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 37, key: "vw_knock_3", label: "Knock correction · cylinder 3", unit: "degrees", width: 2, factor: 0.01, offset: 0.0, format: "int", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 38, key: "vw_knock_4", label: "Knock correction · cylinder 4", unit: "degrees", width: 2, factor: 0.01, offset: 0.0, format: "int", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 39, key: "vw_lambda_actual", label: "Lambda actual", unit: "lambda", width: 2, factor: 0.0009765625, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 40, key: "vw_lambda_target", label: "Lambda target", unit: "lambda", width: 2, factor: 3.0517578125e-05, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 41, key: "vw_rail_actual", label: "High-pressure fuel rail actual", unit: "bar", width: 2, factor: 0.1, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 42, key: "vw_rail_target", label: "High-pressure fuel rail target", unit: "bar", width: 2, factor: 0.1, offset: 0.0, format: "uint", period: 0.1, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 43, key: "vw_low_fuel_actual", label: "Low-pressure fuel actual", unit: "bar", width: 2, factor: 0.001, offset: 0.0, format: "uint", period: 2.0, quality: "unverified", note: "Not verified as measured pressure. Repeated 6.666 bar at engine-off and idle; do not use it to assess fuel supply."),
        .init(id: 44, key: "vw_low_fuel_target", label: "Low-pressure fuel target", unit: "bar", width: 2, factor: 0.001, offset: 0.0, format: "uint", period: 2.0, quality: "command", note: "ECU pressure target; the actual low-side sensor reading is not verified."),
        .init(id: 45, key: "vw_wastegate_actual", label: "Wastegate actual", unit: "%", width: 2, factor: -0.01, offset: 100.0, format: "uint", period: 1.0, quality: "unverified", note: "Reference scale: 100 - raw/100. Open/closed direction and end stops have not been independently confirmed."),
        .init(id: 46, key: "vw_wastegate_target", label: "Wastegate target", unit: "%", width: 2, factor: -0.01, offset: 100.0, format: "uint", period: 1.0, quality: "unverified", note: "Reference scale: 100 - raw/100. Target is a command; end-stop direction is unverified."),
        .init(id: 47, key: "vw_torque_actual", label: "ECU-reported torque", unit: "Nm", width: 2, factor: 0.1, offset: 0.0, format: "int", period: 1.0, quality: "modelled", note: "ECU-reported torque, not measured output. Its torque reference point is unverified."),
        .init(id: 48, key: "vw_torque_target", label: "Requested torque", unit: "Nm", width: 2, factor: 0.1, offset: 0.0, format: "int", period: 1.0, quality: "unverified", note: "Torque request definition/reference point unverified. Do not infer intervention from its difference to reported torque."),
        .init(id: 49, key: "vw_oil_temperature", label: "Oil temperature", unit: "C", width: 2, factor: 0.1, offset: -273.14, format: "uint", period: 5.0, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 50, key: "vw_misfires_total", label: "ECU misfire counter", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 3.0, quality: "unverified", note: "Aggregate ECU counter. Counting/reset window and monitor availability are unverified; zero does not establish no misfires."),
        .init(id: 51, key: "vw_cam_intake", label: "Intake cam position", unit: "degrees", width: 2, factor: -0.1, offset: 30.0, format: "int", period: 2.0, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 52, key: "vw_cam_exhaust", label: "Exhaust cam position", unit: "degrees", width: 2, factor: 0.1, offset: -24.0, format: "int", period: 2.0, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 53, key: "vw_airflow", label: "Air mass flow", unit: "kg/h", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 1.0, quality: "community-defined", note: "ECU response decoded using community definitions; physical accuracy is not independently verified."),
        .init(id: 54, key: "m6_misfires_1", label: "Cylinder 1 · last/current cycle", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Misfire test result for last/current driving cycle. ECU refresh/reset behavior is unverified; not a live event counter. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 55, key: "m6_misfire_average_1", label: "Cylinder 1 · historical average", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Historical average over recent driving cycles (standard definition: last ten). Not newly detected misfires. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 56, key: "m6_misfires_2", label: "Cylinder 2 · last/current cycle", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Misfire test result for last/current driving cycle. ECU refresh/reset behavior is unverified; not a live event counter. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 57, key: "m6_misfire_average_2", label: "Cylinder 2 · historical average", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Historical average over recent driving cycles (standard definition: last ten). Not newly detected misfires. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 58, key: "m6_misfires_3", label: "Cylinder 3 · last/current cycle", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Misfire test result for last/current driving cycle. ECU refresh/reset behavior is unverified; not a live event counter. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 59, key: "m6_misfire_average_3", label: "Cylinder 3 · historical average", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Historical average over recent driving cycles (standard definition: last ten). Not newly detected misfires. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 60, key: "m6_misfires_4", label: "Cylinder 4 · last/current cycle", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Misfire test result for last/current driving cycle. ECU refresh/reset behavior is unverified; not a live event counter. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 61, key: "m6_misfire_average_4", label: "Cylinder 4 · historical average", unit: "count", width: 2, factor: 1.0, offset: 0.0, format: "uint", period: 2.0, quality: "test-result", note: "Historical average over recent driving cycles (standard definition: last ten). Not newly detected misfires. Bluetooth retains the count; monitor minimum/maximum fields are not transmitted."),
        .init(id: 62, key: "air_charge", label: "Estimated air mass per cylinder event", unit: "mg/event", width: 4, factor: 1.0, offset: 0.0, format: "float", period: 1.0, quality: "estimated", note: "Calculated from airflow and RPM for four cylinders/four strokes; not ECU cylinder filling."),
    ]
    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}
