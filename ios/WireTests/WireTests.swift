import XCTest
@testable import WattuneWire

final class WireTests: XCTestCase {
    private var compactGolden: Data { Data([0x57,3,1,2,0x78,0x56,0x34,0x12,1,0,0,0,100,0,0,0,1,0,0,0x0f,0xa0,2,5,0,42]) }
    func testCompactFirmwareGoldenVectorRestoresExactPackets() throws {
        let packets = try BLEPacket.notification(compactGolden)
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[0].bytes.hex, "570201017856341201000000640000000fa00000")
        XCTAssertEqual(packets[1].bytes.hex, "570202017856341202000000690000002a000000")
        XCTAssertEqual(packets[0].value, 1000)
        XCTAssertEqual(packets[1].value, 42)
        XCTAssertEqual(try BLEPacket.notification(packets[0].bytes).count, 1)
    }
    func testCompactRejectsMalformedWholeFrames() {
        for count in 0..<compactGolden.count {
            XCTAssertThrowsError(try BLEPacket.notification(Data(compactGolden.prefix(count))))
        }
        var trailing = compactGolden; trailing.append(0)
        XCTAssertThrowsError(try BLEPacket.notification(trailing))
        let mutations: [(Int, UInt8)] = [(0,0),(2,2),(3,0),(3,17),(16,63),(17,1),(21,0)]
        for (offset, value) in mutations {
            var invalid = compactGolden; invalid[offset] = value
            XCTAssertThrowsError(try BLEPacket.notification(invalid))
        }
        var overflow = compactGolden
        for offset in 8..<12 { overflow[offset] = 255 }
        XCTAssertThrowsError(try BLEPacket.notification(overflow))
    }
    func testCompactEveryChannelPreservesRawBytes() throws {
        for definition in MeasurementDefinition.all {
            var frame: [UInt8] = [0x57,3,1,1,77,0,0,0,1,0,0,0,100,0,0,0,definition.id,0,0]
            let raw = Array([UInt8(0x80) + definition.id, 0xff, 0x42, 0x12].prefix(definition.width))
            frame += raw
            let packets = try BLEPacket.notification(Data(frame))
            XCTAssertEqual(packets.count, 1)
            XCTAssertEqual(packets[0].pid, definition.id)
            XCTAssertEqual(Array(packets[0].bytes[16..<(16 + definition.width)]), raw)
        }
    }
    func testAcknowledgementFloodStaysBoundedAndStopHasPriority() {
        var outbox = ControlOutbox()
        outbox.enqueue(ControlCommand(op: 4, stream: 77, sequence: 1))
        XCTAssertEqual(outbox.next()?.sequence, 1)
        for sequence in UInt32(2)...UInt32(10000) {
            XCTAssertTrue(outbox.enqueue(ControlCommand(op: 4, stream: 77, sequence: sequence)))
        }
        XCTAssertEqual(outbox.pendingCount, 1)
        XCTAssertNil(outbox.next()) // No second CoreBluetooth write until response.
        outbox.enqueue(ControlCommand(op: 2, stream: 77))
        XCTAssertEqual(outbox.pendingCount, 2)
        outbox.completed()
        XCTAssertEqual(outbox.next()?.op, 2)
        outbox.completed()
        XCTAssertEqual(outbox.next()?.sequence, 10000)
        outbox.reset(); XCTAssertNil(outbox.next())
    }
    func testStopCannotOvertakeItsUnsentStart() {
        var outbox = ControlOutbox()
        outbox.enqueue(ControlCommand(op: 6, stream: 77, sequence: 200))
        outbox.enqueue(ControlCommand(op: 2, stream: 77))
        XCTAssertEqual(outbox.next()?.op, 6); outbox.completed()
        XCTAssertEqual(outbox.next()?.op, 2)
    }
    func testFinalAckPrecedesStartingAnotherStream() {
        var outbox = ControlOutbox()
        outbox.enqueue(ControlCommand(op: 4, stream: 77, sequence: 99))
        outbox.enqueue(ControlCommand(op: 6, stream: 88, sequence: 200))
        XCTAssertEqual(outbox.next()?.op, 4); outbox.completed()
        XCTAssertEqual(outbox.next()?.stream, 88)
    }
    func testDiscardCancelsUnsentStartAndOldAcknowledgement() {
        var outbox = ControlOutbox()
        outbox.enqueue(ControlCommand(op: 6, stream: 77, sequence: 200))
        outbox.enqueue(ControlCommand(op: 4, stream: 77, sequence: 10))
        outbox.enqueue(ControlCommand(op: 5, stream: 77))
        XCTAssertEqual(outbox.next()?.op, 5); outbox.completed()
        XCTAssertNil(outbox.next())
    }
    func testConfirmedStopMayDrainWithoutBeingCalledUnconfirmed() {
        var progress = AdapterProgress(); progress.stopAt = 0
        progress.status(at: 20, matchingRecording: true, recordingActive: false)
        XCTAssertNil(progress.problem(at: 21))
    }
    func testSubscriptionIsNotAConfirmedAdapter() {
        var progress = AdapterProgress()
        progress.subscribed(at: 0)
        XCTAssertFalse(progress.fresh(at: 1))
        XCTAssertNil(progress.problem(at: 9))
        XCTAssertEqual(progress.problem(at: 10), .noStatus)
        progress.status(at: 11, matchingRecording: false)
        XCTAssertTrue(progress.fresh(at: 12))
        XCTAssertFalse(progress.fresh(at: 16))
        XCTAssertEqual(progress.problem(at: 21), .statusLost)
    }
    func testOldStatusCannotConfirmNewRecording() {
        var progress = AdapterProgress()
        progress.startAt = 5
        progress.status(at: 14, matchingRecording: false)
        XCTAssertEqual(progress.problem(at: 15), .startUnconfirmed)
        progress.status(at: 16, matchingRecording: true)
        XCTAssertNil(progress.startAt)
        XCTAssertNil(progress.problem(at: 16))
    }
    func testFinishingHasBoundedWaitEvenWithContinuingStatus() {
        var progress = AdapterProgress()
        progress.stopAt = 20
        progress.status(at: 34, matchingRecording: true)
        XCTAssertNil(progress.problem(at: 34))
        XCTAssertEqual(progress.problem(at: 35), .stopUnconfirmed)
        progress.finished()
        XCTAssertNil(progress.problem(at: 35))
    }
    func testPythonAndFirmwareGoldenVector() throws {
        let packet = try BLEPacket(XCTUnwrap(Data(hex: "570101017856341201000000640000000c020fa0")))
        XCTAssertEqual(packet.value, 1000)
        XCTAssertEqual(packet.stream, 0x12345678)
        XCTAssertEqual(packet.sequence, 1)
        XCTAssertEqual(packet.tick, 100)
        XCTAssertTrue(packet.demo)
    }
    func testControlVector() {
        XCTAssertEqual(BLEPacket.command(1, stream: 0x12345678).hex, "02017856341200000000")
    }
    func testV2GoldenVector() throws {
        let packet = try BLEPacket(XCTUnwrap(Data(hex: "570201017856341201000000640000000fa00000")))
        XCTAssertEqual(packet.value, 1000)
        XCTAssertEqual(packet.definition?.key, "rpm")
        XCTAssertEqual(packet.version, 2)
    }
    func testEveryV2ChannelFitsOneNotification() throws {
        XCTAssertEqual(MeasurementDefinition.all.count, 62)
        for definition in MeasurementDefinition.all {
            var bytes = [UInt8](repeating: 0, count: 20)
            bytes[0] = 0x57; bytes[1] = 2; bytes[2] = definition.id; bytes[3] = 1
            bytes[4] = 1; bytes[8] = 1
            let packet = try BLEPacket(Data(bytes))
            XCTAssertEqual(packet.definition?.key, definition.key)
            XCTAssertTrue(packet.value.isFinite)
        }
    }
    func testV2StatusAndInvalidPadding() throws {
        let status = try BLEPacket(XCTUnwrap(Data(hex: "5702000601000000000000000000000002000603")))
        XCTAssertTrue(status.active); XCTAssertTrue(status.throttled)
        XCTAssertEqual(status.identity, 2); XCTAssertEqual(status.buffered, 1536)
        XCTAssertEqual(status.readErrors, 3)
        XCTAssertThrowsError(try BLEPacket(XCTUnwrap(Data(hex: "570201010100000001000000000000000fa00001"))))
    }
    func testBadPackets() {
        XCTAssertThrowsError(try BLEPacket(Data(repeating: 0, count: 20)))
        XCTAssertThrowsError(try BLEPacket(Data(repeating: 0, count: 19)))
        XCTAssertNil(Data(hex: "not valid"))
    }
}
