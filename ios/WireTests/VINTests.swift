import Foundation
import XCTest
@testable import WattuneWire

final class VINTests: XCTestCase {
    let request = VINRequest(purpose: .recording, nonce: 0x12345678)
    let match = Data([0x57, 5, 1, 1, 0x78, 0x56, 0x34, 0x12])

    func testOnlyCurrentTransactionCanSelectACar() {
        XCTAssertEqual(request.command.bytes.hex, "020a7856341201000000")
        XCTAssertEqual(request.result(match)?.profile, .gli)
        XCTAssertNil(request.result(Data(match.dropLast())))
        XCTAssertNil(VINRequest(purpose: .scan, nonce: request.nonce).result(match))
        XCTAssertNil(VINRequest(purpose: .preview, nonce: request.nonce).result(match))
        XCTAssertNil(VINRequest(purpose: .recording, nonce: 1).result(match))
        for code: UInt8 in [0, 2, 3, 4, 5, 6, 255] {
            var other = match
            other[3] = code
            XCTAssertNil(request.result(other)?.profile)
        }
    }

    func testSavedIdentityRequiresSameStreamAndProfile() throws {
        let header: [String: Any] = ["vehicle_profile": "jetta-gli", "stream_id": request.nonce,
                                      "simulation_rate": 0, "vin_check": match.hex]
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: header)) as? [String: Any])
        func car(_ h: [String: Any], _ demo: Bool = false) -> VehicleProfile? {
            VINRequest.verifiedProfile(header: h, stream: request.nonce, simulated: demo)
        }
        XCTAssertEqual(car(saved), .gli)
        XCTAssertNil(car(saved, true))
        for (key, value) in ["vehicle_profile": "golf-r", "vin_check": "5705010278563412",
                             "stream_id": 12, "simulation_rate": 200] as [String: Any] {
            var changed = saved
            changed[key] = value
            XCTAssertNil(car(changed))
            changed[key] = nil
            XCTAssertNil(car(changed))
        }
    }

    func testUnknownCarHasNoGLIPrivileges() throws {
        var reply = match
        reply[3] = 2
        XCTAssertEqual(request.result(reply), .unknown)  // Older A0, cannot enroll.
        reply.append(Data(UInt8(1)...UInt8(12)))
        let result = try XCTUnwrap(request.result(reply))
        XCTAssertEqual(result.otherCar?.id, "0102030405060708090a0b0c")
        XCTAssertNil(result.profile)
        XCTAssertNil(VINRequest(purpose: .preview, nonce: request.nonce).result(reply))
        XCTAssertNil(VINRequest(purpose: .recording, nonce: 42).result(reply))
        XCTAssertNil(request.result(Data(reply.dropLast())))
        for code: UInt8 in [1, 3, 4, 5, 6, 255] {
            reply[3] = code
            XCTAssertEqual(request.result(reply), .invalid)
        }
        reply[3] = 2
        reply.replaceSubrange(8..<20, with: Data(repeating: 0, count: 12))
        XCTAssertEqual(request.result(reply), .invalid)
        XCTAssertNil(request.result(match)?.otherCar)
    }

    func testSavedProfilesPersistAndStaySeparate() throws {
        let suite = "VINTests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let car = try XCTUnwrap(CarIdentity(token: Data(repeating: 1, count: 12)))
        let second = try XCTUnwrap(CarIdentity(token: Data(repeating: 2, count: 12)))
        var garage = SavedCars(defaults: prefs)
        XCTAssertNil(garage.name(for: car))
        XCTAssertFalse(garage.add(car, name: "  "))
        XCTAssertFalse(garage.add(car, name: "Jetta gli"))
        XCTAssertFalse(garage.add(car, name: String(repeating: "x", count: 51)))
        XCTAssertTrue(garage.add(car, name: "  Golf R  "))
        XCTAssertFalse(garage.add(car, name: "Duplicate"))
        XCTAssertFalse(garage.add(second, name: "golf r"))
        XCTAssertTrue(garage.add(second, name: "GTI"))
        var reopened = SavedCars(defaults: prefs)
        XCTAssertEqual(reopened.name(for: car), "Golf R")
        XCTAssertEqual(reopened.name(for: second), "GTI")
        reopened.forget(car)
        XCTAssertNil(SavedCars(defaults: prefs).name(for: car))
        XCTAssertEqual(SavedCars(defaults: prefs).name(for: second), "GTI")
    }

    func testSegmentVINWaitsForFinalAck() {
        var outbox = ControlOutbox()
        let ack = ControlCommand(op: 4, stream: 123, sequence: 456)
        outbox.enqueue(ack)
        outbox.enqueue(request.command)
        XCTAssertEqual(outbox.next(), ack)
        outbox.completed()
        XCTAssertEqual(outbox.next(), request.command)
    }
}
