import Foundation
import SQLite3
import XCTest
@testable import Foundry

final class CursorComposerAdapterTests: XCTestCase {
    func testQueryReadsCurrentComposerDataFromCursorDiskKV() {
        let query = CursorComposerAdapter.query

        XCTAssertTrue(query.contains("cursorDiskKV"))
        XCTAssertTrue(query.contains("key >= 'composerData:' AND key < 'composerData;'"))
        XCTAssertFalse(query.contains("LIKE 'composerData:%'"))
        XCTAssertTrue(query.contains("workspaceIdentifier.id"))
        XCTAssertFalse(query.contains("UPDATE"))
        XCTAssertFalse(query.contains("DELETE"))
    }

    func testParsesComposerDataRows() throws {
        let row = [
            hex("composer-1"),
            hex("Performance optimization"),
            hex("Edited 3 files"),
            hex("workspace-1"),
            "1785444000000",
            "1785444060000",
            hex("completed"),
            "0",
            "0",
            "0",
            "1",
            "3",
            "42",
            "18"
        ].joined(separator: "\t")

        let snapshot = try XCTUnwrap(CursorComposerAdapter.snapshots(from: row).first)

        XCTAssertEqual(snapshot.id, "composer-1")
        XCTAssertEqual(snapshot.title, "Performance optimization")
        XCTAssertEqual(snapshot.subtitle, "Edited 3 files")
        XCTAssertEqual(snapshot.workspaceID, "workspace-1")
        XCTAssertEqual(snapshot.status, "completed")
        XCTAssertTrue(snapshot.hasUnreadMessages)
        XCTAssertEqual(snapshot.filesChangedCount, 3)
        XCTAssertEqual(snapshot.totalLinesAdded, 42)
        XCTAssertEqual(snapshot.totalLinesRemoved, 18)
    }

    func testDirectSQLiteUsesIndexRangeOverManyBubbleRows() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foundry-cursor-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("state.vscdb")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE cursorDiskKV (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil), SQLITE_OK)
        var insert: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO cursorDiskKV (key, value) VALUES (?, ?);", -1, &insert, nil), SQLITE_OK)
        defer { sqlite3_finalize(insert) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for index in 0..<20_000 {
            sqlite3_reset(insert)
            sqlite3_bind_text(insert, 1, "bubbleId:composer:\(index)", -1, transient)
            sqlite3_bind_text(insert, 2, #"{"type":"bubble","text":"padding"}"#, -1, transient)
            XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
        }
        let composers: [(String, String)] = [
            ("composerData:older", #"{"composerId":"older","name":"Older","createdAt":1700000000000,"lastUpdatedAt":1700000005000,"status":"idle"}"#),
            (
                "composerData:newer",
                #"{"composerId":"newer","name":"Newer","subtitle":"Edited 2 files","workspaceIdentifier":{"id":"ws-1"},"#
                    + #""createdAt":1700000010000,"lastUpdatedAt":1700000020000,"status":"completed","hasUnreadMessages":true,"#
                    + #""filesChangedCount":2,"totalLinesAdded":10,"totalLinesRemoved":3}"#
            ),
            ("composerData:invalid", "not json")
        ]
        for (key, value) in composers {
            sqlite3_reset(insert)
            sqlite3_bind_text(insert, 1, key, -1, transient)
            sqlite3_bind_text(insert, 2, value, -1, transient)
            XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
        }
        XCTAssertEqual(sqlite3_exec(db, "COMMIT;", nil, nil, nil), SQLITE_OK)

        let plan = ReadOnlySQLite.query(at: dbURL.path, sql: "EXPLAIN QUERY PLAN \(CursorComposerAdapter.query)") { stmt in
            ReadOnlySQLite.text(stmt, column: 3)
        }
        XCTAssertTrue(plan?.contains(where: { $0.contains("SEARCH cursorDiskKV") }) == true)
        XCTAssertFalse(plan?.contains(where: { $0.contains("SCAN cursorDiskKV") }) == true)

        let result = CursorComposerAdapter(databaseURL: dbURL).discoverResult()
        XCTAssertTrue(result.isAvailable)
        XCTAssertEqual(result.snapshots.map(\.id), ["newer", "older"])
        XCTAssertEqual(result.snapshots.first?.workspaceID, "ws-1")
        XCTAssertEqual(result.snapshots.first?.hasUnreadMessages, true)
        XCTAssertEqual(result.snapshots.first?.filesChangedCount, 2)
        XCTAssertEqual(result.snapshots.first?.totalLinesAdded, 10)
        XCTAssertEqual(result.snapshots.first?.totalLinesRemoved, 3)
    }

    func testDirectSQLiteHandlesMissingAndLockedDatabases() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foundry-cursor-locked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missing = directory.appendingPathComponent("missing.vscdb")
        let missingResult = CursorComposerAdapter(databaseURL: missing).discoverResult()
        XCTAssertFalse(missingResult.isAvailable)
        XCTAssertTrue(missingResult.snapshots.isEmpty)

        let lockedURL = directory.appendingPathComponent("locked.vscdb")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(lockedURL.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TABLE cursorDiskKV (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "BEGIN EXCLUSIVE TRANSACTION;", nil, nil, nil), SQLITE_OK)
        defer { _ = sqlite3_exec(writer, "ROLLBACK;", nil, nil, nil) }

        let lockedResult = CursorComposerAdapter(databaseURL: lockedURL).discoverResult()
        XCTAssertFalse(lockedResult.isAvailable)
        XCTAssertTrue(lockedResult.snapshots.isEmpty)
    }

    private func hex(_ value: String) -> String {
        Data(value.utf8).map { String(format: "%02X", $0) }.joined()
    }
}
