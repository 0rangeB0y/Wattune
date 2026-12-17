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
    func testGapUsesAdapterTimeAndSurvivesFooterRoundTrip() throws {
        var c = AcquisitionContinuity()
        for tick: UInt32 in [0, 1000, 17689, 17739, 62017] { c.speed(at: tick) }
        c.status(throttled: true)
        c.status(throttled: false)
        let saved = try JSONDecoder().decode(AcquisitionContinuity.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(saved.speedGaps, 2)
        XCTAssertEqual(saved.longestSpeedMs, 44278)
        XCTAssertTrue(saved.reduced)
        XCTAssertEqual(saved.speedSamples, 5)
    }
    func testRestoreDriveAndSegmentWithoutChangingSource() {
        let id = UUID().uuidString
        let saved = RecordingIdentity(header: ["drive_id": id, "label": "Return trip", "segment_index": 3,
                                               "continuous": true, "simulation_rate": 0])
        XCTAssertEqual(saved.driveID, id)
        XCTAssertEqual(saved.label, "Return trip")
        XCTAssertEqual(saved.segment, 3)
        XCTAssertTrue(saved.continuous)
        XCTAssertNil(saved.simulationRate)
        XCTAssertFalse(RecordingIdentity(header: [:]).continuous)
        XCTAssertEqual(RecordingIdentity(header: ["simulation_rate": 400]).simulationRate, 400)
    }
    func testCapacityStopsEvenWithoutSpeed() {
        let p = RollingRecordingPolicy()
        XCTAssertTrue(p.shouldRoll(bytes: RollingRecordingPolicy.stopAt, tick: 0))
        XCTAssertFalse(p.shouldRoll(bytes: RollingRecordingPolicy.stopAt - 1, tick: 0))
    }
}
