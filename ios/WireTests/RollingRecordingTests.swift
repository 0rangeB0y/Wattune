import XCTest
@testable import WattuneWire

final class RollingRecordingTests: XCTestCase {
    func testStopNeedsContinuousFreshSpeedAndTenPercent() {
        var p = RollingRecordingPolicy()
        for t in [UInt32(0), 1000, 2000, 3000] { p.observeSpeed(0, tick: t) }
        XCTAssertFalse(p.shouldRoll(bytes: 1, tick: 3000))
        XCTAssertTrue(p.shouldRoll(bytes: RollingRecordingPolicy.capacity / 10, tick: 3000))
        XCTAssertFalse(p.shouldRoll(bytes: RollingRecordingPolicy.capacity / 10, tick: 5000))
        p.observeSpeed(1, tick: 3100)
        XCTAssertFalse(p.shouldRoll(bytes: RollingRecordingPolicy.capacity / 10, tick: 3100))
    }
    func testStaleZeroDoesNotCreateAStop() {
        var p = RollingRecordingPolicy()
        p.observeSpeed(0, tick: 0); p.observeSpeed(0, tick: 5000)
        XCTAssertFalse(p.shouldRoll(bytes: RollingRecordingPolicy.capacity / 10, tick: 5000))
    }
    func testCapacityStopsEvenWithoutSpeed() {
        let p = RollingRecordingPolicy()
        XCTAssertTrue(p.shouldRoll(bytes: RollingRecordingPolicy.stopAt, tick: 0))
        XCTAssertFalse(p.shouldRoll(bytes: RollingRecordingPolicy.stopAt - 1, tick: 0))
    }
}
