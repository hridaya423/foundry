import CryptoKit
import XCTest
@testable import Foundry

final class FileDigestTests: XCTestCase {
    func testDigestIsRememberedUntilTheFileChanges() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let large = Data(repeating: 7, count: 96 * 1024 * 1024)
        try large.write(to: file)
        let clock = ContinuousClock()

        var first = ""
        let firstTime = try clock.measure { first = try FileDigest.sha256(at: file) }
        var second = ""
        let secondTime = try clock.measure { second = try FileDigest.sha256(at: file) }

        XCTAssertEqual(first, SHA256.hash(data: large).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(second, first)
        XCTAssertLessThan(secondTime * 20, firstTime, "the second read should not hash 96 MB again")

        try Data("changed".utf8).write(to: file)
        XCTAssertEqual(try FileDigest.sha256(at: file), SHA256.hash(data: Data("changed".utf8)).map { String(format: "%02x", $0) }.joined())
    }

    func testEmptyAndMultiChunkFilesMatchCryptoKitSHA256() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-digest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyFile = dir.appendingPathComponent("empty.bin")
        try Data().write(to: emptyFile)
        XCTAssertEqual(try FileDigest.sha256(at: emptyFile), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        var payload = Data(count: 1_048_579)
        payload.withUnsafeMutableBytes { raw in
            for i in 0..<raw.count {
                raw[i] = UInt8(truncatingIfNeeded: (i &* 31) &+ 17)
            }
        }
        let chunkedFile = dir.appendingPathComponent("chunked.bin")
        try payload.write(to: chunkedFile)
        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try FileDigest.sha256(at: chunkedFile), expected)
    }

    func testMissingUnreadableAndDirectoryPathsThrowExpectedErrors() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-digest-err-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("does-not-exist.bin")
        XCTAssertThrowsError(try FileDigest.sha256(at: missing)) { error in
            let cocoa = error as? CocoaError
            XCTAssertEqual(cocoa?.code, .fileReadNoSuchFile)
        }

        XCTAssertThrowsError(try FileDigest.sha256(at: dir))

        let locked = dir.appendingPathComponent("locked.bin")
        try Data("secret".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        if geteuid() != 0 {
            XCTAssertThrowsError(try FileDigest.sha256(at: locked)) { error in
                let cocoa = error as? CocoaError
                XCTAssertEqual(cocoa?.code, .fileReadNoPermission)
            }
        }
    }
}
