import Darwin
import Foundation
import FoundryServices
import SQLite3

struct CodexDesktopThreadSnapshot: Equatable, Sendable {
    let id: String
    let title: String
    let preview: String?
    let cwd: String
    let rolloutPath: String
    let createdAt: Date
    let updatedAt: Date
    let modelProvider: String?
    let model: String?
    let gitBranch: String?
    let threadSource: String?
    let isProcessing: Bool
    let titleIsPrompt: Bool
}

struct CodexDesktopDiscoveryResult: Equatable, Sendable {
    let snapshots: [CodexDesktopThreadSnapshot]
    let isAvailable: Bool
}

struct CodexDesktopThreadAdapter: Sendable {
    typealias QueryRunner = @Sendable (String, String) -> String?
    typealias ActivityResolver = @Sendable (String, Date, Date) -> Bool

    static let defaultMaximumThreads = 80
    static let liveActivityWindow: TimeInterval = 45
    static let sqliteSeparator = "\u{1F}"

    private let databaseURL: URL?
    private let maximumThreads: Int
    private let now: @Sendable () -> Date
    private let queryRunner: QueryRunner?
    private let activityResolver: ActivityResolver

    init(
        databaseURL: URL? = Self.latestDatabaseURL(),
        maximumThreads: Int = Self.defaultMaximumThreads,
        now: @escaping @Sendable () -> Date = Date.init,
        queryRunner: QueryRunner? = nil,
        activityResolver: @escaping ActivityResolver = Self.isRolloutProcessing
    ) {
        self.databaseURL = databaseURL
        self.maximumThreads = min(max(maximumThreads, 1), 128)
        self.now = now
        self.queryRunner = queryRunner
        self.activityResolver = activityResolver
    }

    func discoverResult() -> CodexDesktopDiscoveryResult {
        guard let databaseURL, FileManager.default.fileExists(atPath: databaseURL.path) else {
            return CodexDesktopDiscoveryResult(snapshots: [], isAvailable: false)
        }
        let currentTime = now()
        if let queryRunner {
            guard let output = queryRunner(Self.threadsQuery(limit: maximumThreads), databaseURL.path) else {
                return CodexDesktopDiscoveryResult(snapshots: [], isAvailable: false)
            }
            return CodexDesktopDiscoveryResult(
                snapshots: Self.snapshots(
                    fromSQLiteOutput: output,
                    now: currentTime,
                    maximumThreads: maximumThreads,
                    activityResolver: activityResolver
                ),
                isAvailable: true
            )
        }
        guard let snapshots = Self.discoverDirectly(
            at: databaseURL.path,
            now: currentTime,
            maximumThreads: maximumThreads,
            activityResolver: activityResolver
        ) else {
            return CodexDesktopDiscoveryResult(snapshots: [], isAvailable: false)
        }
        return CodexDesktopDiscoveryResult(snapshots: snapshots, isAvailable: true)
    }

    static func threadsQuery(limit: Int = defaultMaximumThreads) -> String {
        let boundedLimit = min(max(limit, 1), 128)
        return """
        SELECT id, rollout_path, COALESCE(created_at_ms, created_at * 1000),
               COALESCE(updated_at_ms, updated_at * 1000), title, cwd,
               archived, model_provider, model, git_branch,
               first_user_message, preview, thread_source
        FROM threads
        WHERE source = 'vscode' AND archived = 0
          AND (title <> '' OR preview <> '' OR first_user_message <> '')
        ORDER BY COALESCE(recency_at_ms, updated_at_ms, updated_at * 1000) DESC
        LIMIT \(boundedLimit);
        """
    }

    static func snapshots(
        fromSQLiteOutput output: String,
        now: Date,
        maximumThreads: Int = defaultMaximumThreads,
        activityResolver: @escaping ActivityResolver = Self.isRolloutProcessing
    ) -> [CodexDesktopThreadSnapshot] {
        var result: [CodexDesktopThreadSnapshot] = []
        var seenIDs: Set<String> = []
        let maximum = min(max(maximumThreads, 1), 128)

        for row in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < maximum else { break }
            let fields = row.split(separator: Character(sqliteSeparator), omittingEmptySubsequences: false)
            guard fields.count >= 13,
                  let id = decodeHex(String(fields[0]), maximum: 256),
                  let rolloutPath = decodeHex(String(fields[1]), maximum: 4_096),
                  let titleValue = decodeHex(String(fields[4]), maximum: 160),
                  let cwd = decodeHex(String(fields[5]), maximum: 4_096),
                  let createdAt = unixMillisecondsDate(String(fields[2])),
                  let updatedAt = unixMillisecondsDate(String(fields[3])),
                  seenIDs.insert(id).inserted else {
                continue
            }
            let title = firstDisplayLine(titleValue)
                ?? decodeHex(String(fields[10]), maximum: 160).flatMap(firstDisplayLine)
                ?? "Codex thread"
            let firstUserMessage = decodeHex(String(fields[10]), maximum: 4_000).flatMap(firstDisplayLine)
            let preview = decodeHex(String(fields[11]), maximum: 4_000).flatMap(firstDisplayLine)
                ?? decodeHex(String(fields[10]), maximum: 4_000).flatMap(firstDisplayLine)
            result.append(CodexDesktopThreadSnapshot(
                id: id,
                title: title,
                preview: preview,
                cwd: cwd,
                rolloutPath: rolloutPath,
                createdAt: createdAt,
                updatedAt: updatedAt,
                modelProvider: decodeHex(String(fields[7]), maximum: 160).flatMap(nonEmpty),
                model: decodeHex(String(fields[8]), maximum: 160).flatMap(nonEmpty),
                gitBranch: decodeHex(String(fields[9]), maximum: 160).flatMap(nonEmpty),
                threadSource: decodeHex(String(fields[12]), maximum: 160).flatMap(nonEmpty),
                isProcessing: activityResolver(rolloutPath, updatedAt, now),
                titleIsPrompt: firstUserMessage != nil && normalizedForComparison(title) == normalizedForComparison(firstUserMessage!)
            ))
        }
        return result
    }

    static func isRolloutProcessing(rolloutPath: String, updatedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        guard age >= -5, age <= liveActivityWindow else { return false }

        let fd = Darwin.open(rolloutPath, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return false }
        let fileSize = Int(info.st_size)

        let fastWindow = 8 * 1_024
        let fullWindow = 96 * 1_024
        if fileSize > fastWindow {
            let fastStart = fileSize - fastWindow
            if let result = scanRolloutTail(fd: fd, offset: fastStart, length: fastWindow, skipFirstPartialLine: true) {
                return result
            }
        }
        let fullStart = fileSize > fullWindow ? fileSize - fullWindow : 0
        return scanRolloutTail(fd: fd, offset: fullStart, length: fileSize - fullStart, skipFirstPartialLine: false) ?? false
    }

    static func latestDatabaseURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let root = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        let roots = [root, root.appendingPathComponent("sqlite", isDirectory: true)]
        let candidates = roots.flatMap { directory -> [URL] in
            FileManager.default.contentsOfDirectoryIfPresent(
                at: directory,
                keys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )?.filter { $0.lastPathComponent.hasPrefix("state_") && $0.pathExtension == "sqlite" } ?? []
        }
        return candidates.max { lhs, rhs in
            let left = lhs.fileResourceValues([.contentModificationDateKey])?.contentModificationDate ?? .distantPast
            let right = rhs.fileResourceValues([.contentModificationDateKey])?.contentModificationDate ?? .distantPast
            return left < right
        }
    }

    private static func discoverDirectly(
        at databasePath: String,
        now: Date,
        maximumThreads: Int,
        activityResolver: @escaping ActivityResolver
    ) -> [CodexDesktopThreadSnapshot]? {
        let maximum = min(max(maximumThreads, 1), 128)
        var seenIDs: Set<String> = []
        return ReadOnlySQLite.query(at: databasePath, sql: threadsQuery(limit: maximum)) { statement in
            guard seenIDs.count < maximum,
                  let id = boundedPrefix(statement, column: 0, maximumBytes: 256),
                  let rolloutPath = boundedPrefix(statement, column: 1, maximumBytes: 4_096),
                  let createdAt = unixMillisecondsDate(ReadOnlySQLite.double(statement, column: 2)),
                  let updatedAt = unixMillisecondsDate(ReadOnlySQLite.double(statement, column: 3)),
                  let titleValue = boundedPrefix(statement, column: 4, maximumBytes: 160),
                  let cwd = boundedPrefix(statement, column: 5, maximumBytes: 4_096),
                  seenIDs.insert(id).inserted else {
                return nil
            }
            let firstUserMessageShort = boundedPrefix(statement, column: 10, maximumBytes: 160)
            let title = firstDisplayLine(titleValue)
                ?? firstUserMessageShort.flatMap(firstDisplayLine)
                ?? "Codex thread"
            let firstUserMessage = boundedPrefix(statement, column: 10, maximumBytes: 4_000).flatMap(firstDisplayLine)
            let preview = boundedPrefix(statement, column: 11, maximumBytes: 4_000).flatMap(firstDisplayLine)
                ?? firstUserMessage
            return CodexDesktopThreadSnapshot(
                id: id,
                title: title,
                preview: preview,
                cwd: cwd,
                rolloutPath: rolloutPath,
                createdAt: createdAt,
                updatedAt: updatedAt,
                modelProvider: boundedPrefix(statement, column: 7, maximumBytes: 160),
                model: boundedPrefix(statement, column: 8, maximumBytes: 160),
                gitBranch: boundedPrefix(statement, column: 9, maximumBytes: 160),
                threadSource: boundedPrefix(statement, column: 12, maximumBytes: 160),
                isProcessing: activityResolver(rolloutPath, updatedAt, now),
                titleIsPrompt: firstUserMessage != nil && normalizedForComparison(title) == normalizedForComparison(firstUserMessage!)
            )
        }
    }

    private static func scanRolloutTail(fd: Int32, offset: Int, length: Int, skipFirstPartialLine: Bool) -> Bool? {
        guard length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        var totalRead = 0
        while totalRead < length {
            let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                guard let base = bytes.baseAddress else { return -1 }
                return Darwin.pread(fd, base.advanced(by: totalRead), length - totalRead, off_t(offset + totalRead))
            }
            if count > 0 {
                totalRead += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        guard totalRead > 0 else { return nil }

        return buffer.withUnsafeBufferPointer { bytes -> Bool? in
            guard let baseAddress = bytes.baseAddress else { return nil }
            var minIndex = 0
            if skipFirstPartialLine {
                while minIndex < totalRead && bytes[minIndex] != 0x0A {
                    minIndex += 1
                }
                if minIndex < totalRead { minIndex += 1 }
                guard minIndex < totalRead else { return nil }
            }

            var lineEnd = totalRead
            while lineEnd > minIndex {
                while lineEnd > minIndex && bytes[lineEnd - 1] == 0x0A {
                    lineEnd -= 1
                }
                guard lineEnd > minIndex else { break }
                var lineStart = lineEnd
                while lineStart > minIndex && bytes[lineStart - 1] != 0x0A {
                    lineStart -= 1
                }
                if let result = classifyRolloutLine(baseAddress: baseAddress, start: lineStart, end: lineEnd) {
                    return result
                }
                lineEnd = lineStart
            }
            return nil
        }
    }

    private static func classifyRolloutLine(baseAddress: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool? {
        var trimmedStart = start
        while trimmedStart < end {
            let byte = baseAddress[trimmedStart]
            if byte == 0x20 || byte == 0x09 || byte == 0x0D {
                trimmedStart += 1
            } else {
                break
            }
        }
        guard trimmedStart < end, baseAddress[trimmedStart] == 0x7B else { return nil }
        let lineData = Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress.advanced(by: trimmedStart)),
            count: end - trimmedStart,
            deallocator: .none
        )
        guard let object = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
              let payload = object["payload"] as? [String: Any],
              let type = payload["type"] as? String else {
            return nil
        }
        switch type {
        case "task_complete", "turn_aborted", "task_failed":
            return false
        case "task_started", "turn_started", "agent_reasoning", "reasoning", "function_call",
             "function_call_output", "custom_tool_call", "custom_tool_call_output", "message", "token_count":
            return true
        default:
            return nil
        }
    }

    private static func boundedPrefix(_ statement: OpaquePointer, column: Int32, maximumBytes: Int) -> String? {
        guard let raw = ReadOnlySQLite.text(statement, column: column), raw.isEmpty == false else { return nil }
        let sliced: String
        if raw.utf8.count <= maximumBytes {
            sliced = raw
        } else {
            var end = raw.utf8.index(raw.utf8.startIndex, offsetBy: maximumBytes)
            while end > raw.startIndex && raw.unicodeScalars.indices.contains(end) == false {
                end = raw.utf8.index(before: end)
            }
            sliced = String(raw[..<end])
        }
        return nonEmpty(sliced)
    }

    private static func unixMillisecondsDate(_ milliseconds: Double?) -> Date? {
        guard let milliseconds, milliseconds > 0, milliseconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1_000)
    }

    private static func unixMillisecondsDate(_ raw: String) -> Date? {
        unixMillisecondsDate(Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private static func decodeHex(_ value: String, maximum: Int) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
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
        return String(data: Data(bytes), encoding: .utf8).flatMap(nonEmpty)
    }

    private static func firstDisplayLine(_ value: String) -> String? {
        nonEmpty(value.components(separatedBy: .newlines).first ?? value)
    }

    private static func nonEmpty(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func normalizedForComparison(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
