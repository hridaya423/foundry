import Foundation
import SQLite3
import XCTest
@testable import Foundry

final class CodexDesktopThreadAdapterTests: XCTestCase {
    func testQueryTargetsAuthoritativeDesktopCatalog() {
        let query = CodexDesktopThreadAdapter.threadsQuery(limit: 9)

        XCTAssertTrue(query.contains("source = 'vscode'"))
        XCTAssertTrue(query.contains("archived = 0"))
        XCTAssertTrue(query.contains("rollout_path"))
        XCTAssertFalse(query.contains("hex("))
        XCTAssertTrue(query.contains("LIMIT 9"))
        XCTAssertFalse(query.contains("INSERT"))
        XCTAssertFalse(query.contains("UPDATE"))
        XCTAssertFalse(query.contains("DELETE"))
    }

    func testParsesHexRowsAndDeduplicatesThreads() throws {
        let now = Date()
        let row = makeRow(
            id: "thread-1",
            rolloutPath: "/tmp/rollout.jsonl",
            createdAt: now.addingTimeInterval(-60),
            updatedAt: now,
            title: "Title\nignored",
            cwd: "/tmp/foundry",
            modelProvider: "openai",
            model: "gpt-test",
            gitBranch: "main",
            firstUserMessage: "Prompt",
            preview: "Preview\nignored",
            threadSource: "user"
        )

        let snapshots = CodexDesktopThreadAdapter.snapshots(
            fromSQLiteOutput: row + "\n" + row,
            now: now,
            activityResolver: { _, _, _ in true }
        )
        let snapshot = try XCTUnwrap(snapshots.first)

        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshot.title, "Title")
        XCTAssertEqual(snapshot.preview, "Preview")
        XCTAssertEqual(snapshot.cwd, "/tmp/foundry")
        XCTAssertEqual(snapshot.model, "gpt-test")
        XCTAssertTrue(snapshot.isProcessing)
        XCTAssertFalse(snapshot.titleIsPrompt)
    }

    func testPromptTitleIsMarkedForSummarization() throws {
        let now = Date()
        let row = makeRow(
            id: "thread-1",
            rolloutPath: "/tmp/rollout.jsonl",
            createdAt: now.addingTimeInterval(-60),
            updatedAt: now,
            title: "Research wearable health tracking",
            cwd: "/tmp/foundry",
            modelProvider: "openai",
            model: "gpt-test",
            gitBranch: "main",
            firstUserMessage: "Research wearable health tracking",
            preview: "Research wearable health tracking",
            threadSource: "user"
        )

        let snapshot = try XCTUnwrap(CodexDesktopThreadAdapter.snapshots(
            fromSQLiteOutput: row,
            now: now,
            activityResolver: { _, _, _ in false }
        ).first)

        XCTAssertTrue(snapshot.titleIsPrompt)
    }

    func testCompletedRolloutIsNotProcessing() throws {
        let rollout = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-codex-\(UUID().uuidString).jsonl")
        try Data("""
        {"payload":{"type":"task_started"}}
        {"payload":{"type":"task_complete"}}
        """.utf8).write(to: rollout)
        defer { try? FileManager.default.removeItem(at: rollout) }

        XCTAssertFalse(CodexDesktopThreadAdapter.isRolloutProcessing(
            rolloutPath: rollout.path,
            updatedAt: Date(),
            now: Date()
        ))
    }

    func testRecentNonterminalRolloutIsProcessing() throws {
        let rollout = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-codex-\(UUID().uuidString).jsonl")
        try Data("""
        {"payload":{"type":"task_started"}}
        {"payload":{"type":"custom_tool_call"}}
        """.utf8).write(to: rollout)
        defer { try? FileManager.default.removeItem(at: rollout) }

        XCTAssertTrue(CodexDesktopThreadAdapter.isRolloutProcessing(
            rolloutPath: rollout.path,
            updatedAt: Date(),
            now: Date()
        ))
    }

    func testReverseRolloutScanHandlesLargeFilesFallbackWindowAndMalformedLines() throws {
        let rollout = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-codex-large-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: rollout) }
        let now = Date()

        // Active event sits > 8 KB from EOF (behind unrecognized noise), exercising fallback to the 96 KB window.
        var lines: [String] = []
        lines.append(String(repeating: "x", count: 20_000))
        lines.append(#"{"payload":{"type":"task_started"}}"#)
        for index in 0..<200 {
            lines.append(#"{"payload":{"type":"unrecognized_heartbeat","n":\#(index),"pad":"\#(String(repeating: "a", count: 80))"}}"#)
        }
        lines.append("not valid json")
        lines.append("")
        try Data((lines.joined(separator: "\r\n") + "\n\n").utf8).write(to: rollout)

        XCTAssertTrue(CodexDesktopThreadAdapter.isRolloutProcessing(rolloutPath: rollout.path, updatedAt: now, now: now))

        // Appending a terminal event flips it immediately to false.
        let completed = lines.joined(separator: "\n") + "\n" + #"{"payload":{"type":"turn_aborted"}}"# + "\n"
        try Data(completed.utf8).write(to: rollout)
        XCTAssertFalse(CodexDesktopThreadAdapter.isRolloutProcessing(rolloutPath: rollout.path, updatedAt: now, now: now))

        // Stale updatedAt always returns false.
        XCTAssertFalse(CodexDesktopThreadAdapter.isRolloutProcessing(
            rolloutPath: rollout.path,
            updatedAt: now.addingTimeInterval(-(CodexDesktopThreadAdapter.liveActivityWindow + 10)),
            now: now
        ))
    }

    func testDirectSQLiteDiscoversCodexThreadsWithoutSubprocess() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foundry-codex-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("state_1.sqlite")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE threads (
            id TEXT, rollout_path TEXT, created_at INTEGER, created_at_ms INTEGER,
            updated_at INTEGER, updated_at_ms INTEGER, recency_at_ms INTEGER,
            title TEXT, cwd TEXT, source TEXT, archived INTEGER,
            model_provider TEXT, model TEXT, git_branch TEXT,
            first_user_message TEXT, preview TEXT, thread_source TEXT
        );
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        let sql = """
        INSERT INTO threads VALUES
            ('t-live', '/tmp/r1.jsonl', 0, \(nowMs - 5_000), 0, \(nowMs), \(nowMs), 'Prompt title', '/tmp/repo', 'vscode', 0,
             'openai', 'gpt-5', 'main', 'Prompt title', 'Preview line\nsecond', 'user'),
            ('t-archived', '/tmp/r2.jsonl', 0, \(nowMs - 5_000), 0, \(nowMs), \(nowMs + 100), 'Archived', '/tmp/repo', 'vscode', 1,
             'openai', 'gpt-5', 'main', 'Archived', 'Archived', 'user'),
            ('t-other', '/tmp/r3.jsonl', 0, \(nowMs - 5_000), 0, \(nowMs), \(nowMs + 200), 'CLI', '/tmp/repo', 'cli', 0,
             'openai', 'gpt-5', 'main', 'CLI', 'CLI', 'user');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let adapter = CodexDesktopThreadAdapter(
            databaseURL: dbURL,
            now: { now },
            activityResolver: { path, _, _ in path == "/tmp/r1.jsonl" }
        )
        let result = adapter.discoverResult()
        XCTAssertTrue(result.isAvailable)
        XCTAssertEqual(result.snapshots.count, 1)
        let first = try XCTUnwrap(result.snapshots.first)
        XCTAssertEqual(first.id, "t-live")
        XCTAssertEqual(first.preview, "Preview line")
        XCTAssertTrue(first.isProcessing)
        XCTAssertTrue(first.titleIsPrompt)
    }

    private func makeRow(
        id: String,
        rolloutPath: String,
        createdAt: Date,
        updatedAt: Date,
        title: String,
        cwd: String,
        modelProvider: String,
        model: String,
        gitBranch: String,
        firstUserMessage: String,
        preview: String,
        threadSource: String
    ) -> String {
        [
            hex(id),
            hex(rolloutPath),
            String(Int(createdAt.timeIntervalSince1970 * 1_000)),
            String(Int(updatedAt.timeIntervalSince1970 * 1_000)),
            hex(title),
            hex(cwd),
            "0",
            hex(modelProvider),
            hex(model),
            hex(gitBranch),
            hex(firstUserMessage),
            hex(preview),
            hex(threadSource)
        ].joined(separator: CodexDesktopThreadAdapter.sqliteSeparator)
    }

    private func hex(_ value: String) -> String {
        Data(value.utf8).map { String(format: "%02X", $0) }.joined()
    }
}
