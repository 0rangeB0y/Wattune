import XCTest
@testable import WattuneWire

final class DriveUploadTests: XCTestCase {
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
