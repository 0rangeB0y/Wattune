import XCTest
@testable import WattuneWire

final class WireTests: XCTestCase {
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
