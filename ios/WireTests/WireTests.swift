import XCTest
@testable import WattuneWire

final class WireTests: XCTestCase {
    func testPythonAndFirmwareGoldenVector() throws {
        let packet = try BLEPacket(XCTUnwrap(Data(hex: "570101017856341201000000640000000c020fa0")))
        XCTAssertEqual(packet.value, 1000)
        XCTAssertEqual(packet.stream, 0x12345678)
        XCTAssertEqual(packet.sequence, 1)
        XCTAssertEqual(packet.tick, 100)
        XCTAssertTrue(packet.demo)
    }
    func testControlVector() {
        XCTAssertEqual(BLEPacket.command(1, stream: 0x12345678).hex, "01017856341200000000")
    }
    func testBadPackets() {
        XCTAssertThrowsError(try BLEPacket(Data(repeating: 0, count: 20)))
        XCTAssertThrowsError(try BLEPacket(Data(repeating: 0, count: 19)))
        XCTAssertNil(Data(hex: "not valid"))
    }
}
