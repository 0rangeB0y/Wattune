import Foundation
import XCTest
@testable import WattuneWire

final class RecordingCatalogTests: XCTestCase {
    // macOS can return /private/var for a /var temporary directory, and
    // enumerated URLs may have a base URL. Compare the actual on-disk paths.
    private func filePath(_ url: URL) -> String {
        url.absoluteURL.resolvingSymlinksInPath().standardizedFileURL.path
    }
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }
    private func write(_ filename: String, date: String = "2026-12-08T12:00:00.000Z",
                       label: String = "Phone drive", demo: Bool = false,
                       drive: String? = nil, segment: Int? = nil,
                       ending: String = "stopped") throws -> URL {
        let url = directory.appendingPathComponent(filename)
        var header: [String:Any] = ["type":"session", "schema":1, "label":label, "created_utc":date]
        if let drive = drive { header["drive_id"] = drive }
        if let segment = segment { header["segment_index"] = segment }
        let packet = demo ? "5702000101000000000000000000000000000000" : "5702000001000000000000000000000002000000"
        var data = try JSONSerialization.data(withJSONObject: header);data.append(10)
        data.append(try JSONSerialization.data(withJSONObject: ["type":"packet", "packet_hex":packet]));data.append(10)
        data.append(try JSONSerialization.data(withJSONObject: ["type":"end", "reason":ending]));data.append(10)
        try data.write(to: url)
        return url
    }
    func testGapDetailsSurviveCatalogScanAndOldFilesStayUnknown() throws {
        _ = try write("old.wattune")
        let url = try write("new.wattune")
        var quality = AcquisitionContinuity()
        quality.speed(at: 100)
        quality.speed(at: 16789)
        quality.status(throttled: true)
        var lines = try Data(contentsOf: url).split(separator: 10).map { Data($0) }
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(quality))
        let footer: [String: Any] = ["type": "end", "reason": "stopped", "sequence_gaps": 0, "continuity": object]
        lines[lines.count-1] = try JSONSerialization.data(withJSONObject: footer)
        var output = Data()
        for line in lines { output.append(line); output.append(10) }
        try output.write(to: url)
        let rows = RecordingCatalog.scan(directory: directory)
        let saved = try XCTUnwrap(rows.first { filePath($0.url) == filePath(url) })
        XCTAssertEqual(saved.continuity?.longestSpeedMs, 16689)
        XCTAssertEqual(saved.continuity?.speedGaps, 1)
        XCTAssertEqual(saved.continuity?.reduced, true)
        XCTAssertEqual(saved.lostPackets, 0)
        XCTAssertNil(rows.first { filePath($0.url) != filePath(url) }?.continuity)
    }
    func testHeaderDatesOverrideRandomFilenamesAndDiskModificationDates() throws {
        let older = try write("ZZZ.wattune", date:"2026-12-07T12:00:00Z")
        let newer = try write("AAA.wattune", date:"2026-12-08T12:00:00.100Z")
        try FileManager.default.setAttributes([.modificationDate:Date()], ofItemAtPath:older.path)
        let rows = RecordingCatalog.scan(directory: directory)
        XCTAssertEqual(rows.map { filePath($0.url) }, [newer, older].map(filePath))
        XCTAssertEqual(rows[0].ending, .stopped)
        XCTAssertEqual(rows[0].source, .car)
    }
    func testSourceComesFromPacketNotFilenameOrLabel() throws {
        let car = try write("SIMULATION.wattune", label:"Simulation throughput")
        let demo = try write("Real car.wattune", label:"Car drive", demo:true)
        let rows = RecordingCatalog.scan(directory:directory)
        XCTAssertEqual(rows.first { filePath($0.url) == filePath(car) }?.source, .car)
        XCTAssertEqual(rows.first { filePath($0.url) == filePath(demo) }?.source, .simulation)
    }
    func testActiveAndOtherFilesAreExcludedAndMalformedFilesRemainAccessible() throws {
        _ = try write("Active.wattune")
        _ = try write("notes.json")
        let corrupt = directory.appendingPathComponent("broken.wattune")
        try Data("broken".utf8).write(to:corrupt)
        let timestamp = Date(timeIntervalSince1970:1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate:timestamp], ofItemAtPath:corrupt.path)
        let rows = RecordingCatalog.scan(directory:directory)
        XCTAssertEqual(rows.count,1)
        XCTAssertEqual(filePath(rows[0].url), filePath(corrupt))
        XCTAssertEqual(rows[0].source,.unknown)
        XCTAssertEqual(rows[0].ending,.unknown)
        XCTAssertEqual(rows[0].date.timeIntervalSince1970,timestamp.timeIntervalSince1970,accuracy:1)
    }
    func testTruncatedFinalLineDoesNotClaimStopped() throws {
        let file = try write("partial.wattune")
        var data = try Data(contentsOf:file);data.removeLast()
        try data.write(to:file)
        XCTAssertEqual(RecordingCatalog.scan(directory:directory).first?.ending,.unknown)
    }
    func testLargeSparseRecordingNeedsOnlyPrefixAndTail() throws {
        let file = try write("large.wattune",label:"Long drive")
        let handle = try FileHandle(forWritingTo:file)
        try handle.seek(toOffset:32 * 1024 * 1024)
        try handle.write(contentsOf:Data("\n{\"type\":\"end\",\"reason\":\"interrupted\"}\n".utf8))
        try handle.close()
        let item = try XCTUnwrap(RecordingCatalog.scan(directory:directory).first)
        XCTAssertGreaterThan(item.sizeBytes,32 * 1024 * 1024)
        XCTAssertEqual(item.label,"Long drive")
        XCTAssertEqual(item.source,.car)
        XCTAssertEqual(item.ending,.interrupted)
    }
    func testSegmentsGroupOnlyByValidDriveIDAndKeepChronologicalOrder() throws {
        let drive = UUID().uuidString
        let second = try write("second.wattune",date:"2026-12-08T12:10:00Z",drive:drive,segment:2)
        let first = try write("first.wattune",drive:drive,segment:1)
        _ = try write("legacy-one.wattune")
        _ = try write("legacy-two.wattune")
        _ = try write("invalid-one.wattune",drive:"not-a-drive")
        _ = try write("invalid-two.wattune",drive:"not-a-drive")
        let groups = RecordingCatalog.groups(RecordingCatalog.scan(directory:directory))
        XCTAssertEqual(groups.count,5)
        XCTAssertEqual(groups[0].recordings.map { filePath($0.url) }, [first, second].map(filePath))
        XCTAssertEqual(groups[0].source,.car)
    }
    func testEmptyDirectoryHasNoRecordings() {
        XCTAssertTrue(RecordingCatalog.scan(directory:directory).isEmpty)
    }
}
