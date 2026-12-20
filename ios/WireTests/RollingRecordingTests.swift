import XCTest
@testable import WattuneWire

final class RollingRecordingTests: XCTestCase {
    private func parked(speed: Double = 0, running: Bool = true) -> ParkedShutdown {
        var state = ParkedShutdown()
        for t: UInt32 in [0, 800, 1500, 2200, 2940] {
            state.observe(id: 2, value: speed, tick: t)
        }
        // Relative timing of the final NY file. Standard RPM and speed end
        // early, then the VW channel observes a sustained engine shutdown.
        if running { state.observe(id: 23, value: 562, tick: 3320) }
        for t in stride(from: UInt32(3820), through: UInt32(24520), by: 100) {
            state.observe(id: 23, value: 0, tick: t)
        }
        return state
    }
    func testParkedShutdownRequiresSilenceAndDrainedBuffer() {
        let state = parked()
        XCTAssertFalse(state.shouldStop(at: 27559, lastSample: 24560, caughtUp: true))
        XCTAssertTrue(state.shouldStop(at: 27560, lastSample: 24560, caughtUp: true))
        XCTAssertTrue(state.parkedAtDisconnect(lastSample: 24560))
        XCTAssertFalse(state.shouldStop(at: 33000, lastSample: 24560, caughtUp: false))
        XCTAssertTrue(state.shouldStop(at: 33000, lastSample: 24560, caughtUp: true))
        XCTAssertFalse(state.shouldStop(at: 33000, lastSample: 24200, caughtUp: true))
        XCTAssertFalse(state.shouldStop(at: 38000, lastSample: 27000, caughtUp: true))
        XCTAssertFalse(state.shouldStop(at: 95000, lastSample: 24560, caughtUp: true))
    }
    func testMovingCrankingOrRestartedEngineCannotTriggerShutdown() {
        for state in [parked(speed: 12), parked(running: false), ParkedShutdown()] {
            XCTAssertFalse(state.parkedAtDisconnect(lastSample: 24560))
            XCTAssertFalse(state.shouldStop(at: 33000, lastSample: 24560, caughtUp: true))
        }
        for id: UInt8 in [1, 2, 23] {
            var state = parked()
            state.observe(id: id, value: 1, tick: 24550)
            XCTAssertFalse(state.parkedAtDisconnect(lastSample: 24560))
            XCTAssertFalse(state.shouldStop(at: 33000, lastSample: 24560, caughtUp: true))
        }
        var interrupted = parked()
        interrupted.observe(id: 23, value: 0, tick: 28500)
        XCTAssertFalse(interrupted.shouldStop(at: 37000, lastSample: 28500, caughtUp: true))
    }
    func testDebugChannelsDoNotHideOneAnother() throws {
        var c = AcquisitionContinuity()
        for id: UInt8 in [1, 2, 31, 39, 41] { c.observe(id: id, tick: 10) }
        c.observe(id: 1, tick: 5261)
        c.observe(id: 2, tick: 1010)
        c.observe(id: 39, tick: 7222)
        c.observe(id: 39, tick: 7000)
        c.observe(id: 31, tick: 100)
        c.observe(id: 41, tick: 150)
        let saved = try JSONDecoder().decode(AcquisitionContinuity.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(saved.rpm?.longestMs, 5251)
        XCTAssertEqual(saved.lambda?.longestMs, 7212)
        XCTAssertEqual(saved.lambda?.overOneSecond, 1)
        XCTAssertEqual(saved.speedGaps, 0)
        XCTAssertEqual(saved.rail?.longestMs, 140)
        XCTAssertEqual(saved.boost?.longestMs, 90)
    }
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
