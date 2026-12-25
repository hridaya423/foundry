import Foundation
import FoundryServices
import SQLite3

struct CursorComposerSnapshot: Equatable, Sendable {
    let id: String
    let title: String?
    let subtitle: String?
    let workspaceID: String?
    let createdAt: Date?
    let updatedAt: Date?
    let status: String?
    let isDraft: Bool
    let hasBlockingPendingActions: Bool
    let hasPendingPlan: Bool
    let hasUnreadMessages: Bool
    let filesChangedCount: Int
    let totalLinesAdded: Int
    let totalLinesRemoved: Int
}

struct CursorComposerDiscoveryResult: Equatable, Sendable {
    let snapshots: [CursorComposerSnapshot]
    let isAvailable: Bool
}

struct CursorComposerAdapter: Sendable {
    typealias QueryRunner = @Sendable (String, String) -> String?

    private let databaseURL: URL?
    private let queryRunner: QueryRunner?

    init(
        databaseURL: URL? = Self.defaultDatabaseURL(),
        queryRunner: QueryRunner? = nil
    ) {
        self.databaseURL = databaseURL
        self.queryRunner = queryRunner
    }

    func discoverResult() -> CursorComposerDiscoveryResult {
        guard let databaseURL, FileManager.default.fileExists(atPath: databaseURL.path) else {
            return CursorComposerDiscoveryResult(snapshots: [], isAvailable: false)
        }
        if let queryRunner {
            guard let output = queryRunner(Self.query, databaseURL.path) else {
                return CursorComposerDiscoveryResult(snapshots: [], isAvailable: false)
            }
            return CursorComposerDiscoveryResult(snapshots: Self.snapshots(from: output), isAvailable: true)
        }
        guard let snapshots = Self.discoverDirectly(at: databaseURL.path) else {
            return CursorComposerDiscoveryResult(snapshots: [], isAvailable: false)
        }
        return CursorComposerDiscoveryResult(snapshots: snapshots, isAvailable: true)
    }

    static let query = """
    SELECT json_extract(value, '$.composerId'),
           json_extract(value, '$.name'),
           json_extract(value, '$.subtitle'),
           json_extract(value, '$.workspaceIdentifier.id'),
           json_extract(value, '$.createdAt'),
           json_extract(value, '$.lastUpdatedAt'),
           json_extract(value, '$.status'),
           json_extract(value, '$.isDraft'),
           json_extract(value, '$.hasBlockingPendingActions'),
           json_extract(value, '$.hasPendingPlan'),
           json_extract(value, '$.hasUnreadMessages'),
           COALESCE(json_extract(value, '$.filesChangedCount'), 0),
           COALESCE(json_extract(value, '$.totalLinesAdded'), 0),
           COALESCE(json_extract(value, '$.totalLinesRemoved'), 0)
    FROM cursorDiskKV
    WHERE key >= 'composerData:' AND key < 'composerData;'
      AND json_valid(value) = 1
      AND json_extract(value, '$.composerId') IS NOT NULL
    ORDER BY CAST(COALESCE(json_extract(value, '$.lastUpdatedAt'), json_extract(value, '$.createdAt'), 0) AS INTEGER) DESC
    LIMIT 32;
    """

    static func snapshots(from output: String) -> [CursorComposerSnapshot] {
        var result: [CursorComposerSnapshot] = []
        var seenIDs: Set<String> = []
        for row in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 14,
                  let id = decodeHex(fields[0], maximum: 256),
                  seenIDs.insert(id).inserted else { continue }
            result.append(CursorComposerSnapshot(
                id: id,
                title: decodeHex(fields[1], maximum: 256).flatMap(nonEmpty),
                subtitle: decodeHex(fields[2], maximum: 512).flatMap(nonEmpty),
                workspaceID: decodeHex(fields[3], maximum: 256).flatMap(nonEmpty),
                createdAt: millisecondsDate(fields[4]),
                updatedAt: millisecondsDate(fields[5]),
                status: decodeHex(fields[6], maximum: 64).flatMap(nonEmpty),
                isDraft: fields[7] == "1",
                hasBlockingPendingActions: fields[8] == "1",
                hasPendingPlan: fields[9] == "1",
                hasUnreadMessages: fields[10] == "1",
                filesChangedCount: Int(fields[11]) ?? 0,
                totalLinesAdded: Int(fields[12]) ?? 0,
                totalLinesRemoved: Int(fields[13]) ?? 0
            ))
        }
        return result
    }

    static func defaultDatabaseURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    }

    private static func discoverDirectly(at databasePath: String) -> [CursorComposerSnapshot]? {
        var seenIDs: Set<String> = []
        return ReadOnlySQLite.query(at: databasePath, sql: query) { statement in
            guard let id = boundedText(statement, column: 0, maximumBytes: 256),
                  id.isEmpty == false,
                  seenIDs.insert(id).inserted else {
                return nil
            }
            return CursorComposerSnapshot(
                id: id,
                title: boundedText(statement, column: 1, maximumBytes: 256).flatMap(nonEmpty),
                subtitle: boundedText(statement, column: 2, maximumBytes: 512).flatMap(nonEmpty),
                workspaceID: boundedText(statement, column: 3, maximumBytes: 256).flatMap(nonEmpty),
                createdAt: millisecondsDate(ReadOnlySQLite.double(statement, column: 4)),
                updatedAt: millisecondsDate(ReadOnlySQLite.double(statement, column: 5)),
                status: boundedText(statement, column: 6, maximumBytes: 64).flatMap(nonEmpty),
                isDraft: ReadOnlySQLite.bool(statement, column: 7),
                hasBlockingPendingActions: ReadOnlySQLite.bool(statement, column: 8),
                hasPendingPlan: ReadOnlySQLite.bool(statement, column: 9),
                hasUnreadMessages: ReadOnlySQLite.bool(statement, column: 10),
                filesChangedCount: ReadOnlySQLite.int(statement, column: 11),
                totalLinesAdded: ReadOnlySQLite.int(statement, column: 12),
                totalLinesRemoved: ReadOnlySQLite.int(statement, column: 13)
            )
        }
    }

    private static func boundedText(_ statement: OpaquePointer, column: Int32, maximumBytes: Int) -> String? {
        guard let value = ReadOnlySQLite.text(statement, column: column),
              value.isEmpty == false,
              value.utf8.count <= maximumBytes else {
            return nil
        }
        return value
    }

    private static func millisecondsDate(_ value: Double?) -> Date? {
        guard let value, value > 0, value.isFinite else { return nil }
        return Date(timeIntervalSince1970: value / 1_000)
    }

    private static func millisecondsDate(_ value: String) -> Date? {
        millisecondsDate(Double(value))
    }

    private static func decodeHex(_ value: String, maximum: Int) -> String? {
        guard value.isEmpty == false, value.count.isMultiple(of: 2), value.count <= maximum * 2 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(data: Data(bytes), encoding: .utf8)
    }

    private static func nonEmpty(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

enum ReadOnlySQLite {
    private static let busyTimeoutMilliseconds: Int32 = 100

    static func withDatabase<T>(at path: String, _ body: (OpaquePointer) -> T?) -> T? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let uri = fileURI(for: path)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, busyTimeoutMilliseconds)
        return body(db)
    }

    static func query<Row>(
        at path: String,
        sql: String,
        parseRow: (OpaquePointer) -> Row?
    ) -> [Row]? {
        withDatabase(at: path) { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            defer { sqlite3_finalize(statement) }
            var rows: [Row] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_ROW {
                    if let row = parseRow(statement) {
                        rows.append(row)
                    }
                } else if result == SQLITE_DONE {
                    return rows
                } else {
                    return nil
                }
            }
        }
    }

    static func fileURI(for path: String) -> String {
        var escaped = path.replacingOccurrences(of: "%", with: "%25")
        escaped = escaped.replacingOccurrences(of: "?", with: "%3F")
        escaped = escaped.replacingOccurrences(of: "#", with: "%23")
        return "file:\(escaped)?mode=ro"
    }

    static func text(_ statement: OpaquePointer, column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, column) else {
            return nil
        }
        let length = Int(sqlite3_column_bytes(statement, column))
        guard length > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: length), as: UTF8.self)
    }

    static func double(_ statement: OpaquePointer, column: Int32) -> Double? {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return Double(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT:
            return sqlite3_column_double(statement, column)
        case SQLITE_TEXT:
            return text(statement, column: column).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        default:
            return nil
        }
    }

    static func int(_ statement: OpaquePointer, column: Int32) -> Int {
        Int(sqlite3_column_int64(statement, column))
    }

    static func bool(_ statement: OpaquePointer, column: Int32) -> Bool {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return sqlite3_column_int64(statement, column) == 1
        case SQLITE_TEXT:
            return text(statement, column: column) == "1"
        default:
            return false
        }
    }
}
