import Foundation

enum DriveUploadRules {
    static func verified(_ meta: [String:Any], id: String?, md5: String, size: Int64, folder: String?, sha256: String) -> Bool {
        guard let id = id, let folder = folder else { return false }
        return meta["trashed"] as? Bool != true && meta["id"] as? String == id && meta["md5Checksum"] as? String == md5 &&
            meta["size"] as? String == String(size) && (meta["parents"] as? [String])?.contains(folder) == true &&
            (meta["appProperties"] as? [String:String])?["wattuneSHA256"] == sha256
    }
    static func delay(_ attempts: Int) -> TimeInterval { min(1800, 5 * pow(2,Double(min(max(0,attempts),9)))) }
    static func resumeOffset(_ range: String?, size: Int64) throws -> Int64 {
        guard let range = range else { return 0 }
        guard range.hasPrefix("bytes=0-"), let end = Int64(range.dropFirst(8)), end >= 0, end < size else { throw WireError.invalid("Invalid upload resume position.") }
        return end + 1
    }
    static func copySuffix(_ source: URL, to destination: URL, offset: Int64) throws {
        let input = try FileHandle(forReadingFrom:source); defer { try? input.close() }
        let size = try input.seekToEnd()
        guard offset >= 0, UInt64(offset) < size else { throw WireError.invalid("Invalid local resume position.") }
        try input.seek(toOffset:UInt64(offset))
        #if os(iOS)
        let attributes: [FileAttributeKey:Any] = [.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        let attributes: [FileAttributeKey:Any] = [:]
        #endif
        guard FileManager.default.createFile(atPath:destination.path,contents:nil,attributes:attributes) else { throw WireError.invalid("Cannot prepare upload file.") }
        let output = try FileHandle(forWritingTo:destination); defer { try? output.close() }
        try output.truncate(atOffset:0)
        while let chunk = try input.read(upToCount:1048576), !chunk.isEmpty { try output.write(contentsOf:chunk) }
        try output.synchronize()
    }
}
