import XCTest
@testable import WattuneWire

final class DriveUploadTests: XCTestCase {
    private func coverage(plan: [String:Any]? = nil, campaign: String = "unitronic-baseline-v1") throws -> Data {
        let row: [String:Any] = ["id":"idle","label":"Idle","achieved_minutes":4.15,"target_minutes":5,"detail":"Warm"]
        var data: [String:Any] = ["schema":1,"campaign":campaign,"vehicle_profile":"jetta-gli",
            "generated_utc":"2026-12-17T15:04:05.001+00:00","accepted_recordings":1,
            "excluded_recordings":0,"items":[row],"review_notes":[]]
        if let plan = plan { data["plan"] = plan }
        return try JSONSerialization.data(withJSONObject:data)
    }
    func testCoverageLegacyAndWrongCampaign() throws {
        let report = try CoverageReport.validated(coverage())
        XCTAssertNil(report.plan)
        XCTAssertEqual(report.groups[0].rows[0].display(249),"4m 9s")
        XCTAssertThrowsError(try CoverageReport.validated(coverage(campaign:"other")))
    }
    func testCoverageRejectsInvalidGridAndDistinguishesObservations() throws {
        let a: [String:Any] = ["id":"cold","label":"Starts","detail":"Measured","value":1,"goal":3,"unit":"count"]
        let b: [String:Any] = ["id":"pedal","label":"Pedal","detail":"Measured","value":3.73,"unit":"seconds"]
        let group: [String:Any] = ["id":"engine","label":"Engine","rows":[a,b]]
        var plan: [String:Any] = ["version":1,"groups":[group],"matrix_ms":Array(repeating:0,count:30),
            "rpm_edges":[1500,2500,3500,4500,5500],"map_edges":[80,120,160,200]]
        let report = try CoverageReport.validated(coverage(plan:plan))
        XCTAssertEqual(report.groups[0].goals.count,1)
        XCTAssertEqual(report.groups[0].collected,0)
        XCTAssertEqual(report.groups[0].rows[1].display(3.73),"3.7s")
        plan["matrix_ms"] = [0]
        XCTAssertThrowsError(try CoverageReport.validated(coverage(plan:plan)))
        plan["matrix_ms"] = Array(repeating:-1,count:30)
        XCTAssertThrowsError(try CoverageReport.validated(coverage(plan:plan)))
    }
    func testResumeOffsets() throws {
        XCTAssertEqual(try DriveUploadRules.resumeOffset(nil, size: 100), 0)
        XCTAssertEqual(try DriveUploadRules.resumeOffset("bytes=0-49", size: 100), 50)
        XCTAssertThrowsError(try DriveUploadRules.resumeOffset("bytes=10-49", size: 100))
        XCTAssertThrowsError(try DriveUploadRules.resumeOffset("bytes=0-100", size: 100))
        XCTAssertThrowsError(try DriveUploadRules.resumeOffset("bytes=0--1", size: 100))
    }
    func testVerificationRequiresIdentityChecksumSizeAndFolder() {
        let good: [String:Any] = ["id":"file", "md5Checksum":"md5", "size":"100", "parents":["folder"], "appProperties":["wattuneSHA256":"sha"]]
        func check(_ meta: [String:Any]) -> Bool { DriveUploadRules.verified(meta,id:"file",md5:"md5",size:100,folder:"folder",sha256:"sha") }
        XCTAssertTrue(check(good))
        for key in ["id", "md5Checksum", "size", "parents", "appProperties"] {
            var bad = good; bad.removeValue(forKey:key); XCTAssertFalse(check(bad))
        }
        var trashed = good; trashed["trashed"] = true; XCTAssertFalse(check(trashed))
    }
    func testSuffixCopyAndRetryBound() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let source = folder.appendingPathComponent("source"), target = folder.appendingPathComponent("upload")
        try Data([1,2,3,4]).write(to:source)
        try DriveUploadRules.copySuffix(source,to:target,offset:2)
        XCTAssertEqual(try Data(contentsOf:target),Data([3,4]))
        XCTAssertEqual(try Data(contentsOf:source),Data([1,2,3,4]))
        XCTAssertThrowsError(try DriveUploadRules.copySuffix(source,to:target,offset:4))
        XCTAssertLessThanOrEqual(DriveUploadRules.delay(1000),1800)
    }
}
