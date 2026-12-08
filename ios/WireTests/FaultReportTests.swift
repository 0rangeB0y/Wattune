import XCTest
@testable import WattuneWire
final class FaultReportTests: XCTestCase {
    private func report(_ code: String, finished: Bool = true) -> Data {
        let modules = Array(repeating: "{\"name\":\"Candidate\",\"state\":1}", count: 27).joined(separator: ",")
        return Data("{\"finished\":\(finished),\"truncated\":false,\"mil\":0,\"obd\":[1,1,1],\"modules\":[\(modules)],\"codes\":[\(code)]}".utf8)
    }
    func testRawVendorCodeIsNotInventedOBDCode() throws {
        let r = try FaultReport.validated(report("{\"module\":19,\"raw\":267,\"status\":9,\"mask\":25,\"kind\":0}"))
        XCTAssertEqual(r.codes[0].identifier, "VW 00010B")
        XCTAssertTrue(r.codes[0].active)
        XCTAssertTrue(r.codes[0].reference?.contains("C110300") == true)
    }
    func testUnavailableStatusBitNotClaimed() throws {
        let r = try FaultReport.validated(report("{\"module\":0,\"raw\":1,\"status\":129,\"mask\":24,\"kind\":0}"))
        XCTAssertFalse(r.codes[0].active)
        XCTAssertFalse(r.codes[0].stateLabel.contains("Warning requested"))
    }
    func testInvalidModuleRejected() {
        XCTAssertThrowsError(try FaultReport.validated(report("{\"module\":27,\"raw\":1,\"status\":9,\"mask\":25,\"kind\":0}")))
    }
    func testStoredVersusActive() throws {
        let r = try FaultReport.validated(report("{\"module\":11,\"raw\":196650,\"status\":8,\"mask\":25,\"kind\":0}"))
        XCTAssertFalse(r.codes[0].active)
        XCTAssertEqual(r.codes[0].stateLabel, "Confirmed")
    }
    func testDefinitionRequiresMatchingModule() throws {
        let r = try FaultReport.validated(report("{\"module\":0,\"raw\":267,\"status\":9,\"mask\":25,\"kind\":0}"))
        XCTAssertNil(r.codes[0].reference)
    }
    func testEmissionCodeRetained() throws {
        let r = try FaultReport.validated(report("{\"module\":0,\"raw\":369,\"status\":0,\"mask\":0,\"kind\":1}"))
        XCTAssertEqual(r.codes[0].identifier, "P0171")
        XCTAssertEqual(r.codes[0].stateLabel, "Stored emissions")
    }
}
