import Foundation
import FoundryServices
import SQLite3
import os

protocol AIChatStoring: Sendable {
    func load() -> [AIChatThread]
    func loadAsync() async -> [AIChatThread]
    func loadResult() -> AIChatLoadResult
    func loadResultAsync() async -> AIChatLoadResult
    func save(_ threads: [AIChatThread])
}

enum AIChatLoadResult: Sendable {
    case loaded([AIChatThread])
    case failed
}

extension AIChatStoring {
    func loadResult() -> AIChatLoadResult { .loaded(load()) }
    func loadResultAsync() async -> AIChatLoadResult { .loaded(await loadAsync()) }
}

struct AIChatThread: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var updatedAt: Date
    var providerProfileID: UUID?
    var messages: [AIChatMessage]

    init(id: UUID = UUID(), title: String, updatedAt: Date = .now, providerProfileID: UUID? = nil, messages: [AIChatMessage] = []) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.providerProfileID = providerProfileID
        self.messages = messages
    }
}

struct AIChatMessage: Identifiable, Codable, Hashable, Sendable {
    enum Role: String, Codable, Hashable, Sendable {
        case user
        case assistant
        case tool
        case system

        fileprivate var sqliteValue: Int32 {
            switch self {
            case .user: return 0
            case .assistant: return 1
            case .tool: return 2
            case .system: return 3
            }
        }

        fileprivate init(sqliteValue: Int32) {
            switch sqliteValue {
            case 0: self = .user
            case 1: self = .assistant
            case 2: self = .tool
            case 3: self = .system
            default: self = .assistant
            }
        }
    }

    let id: UUID
    let role: Role
    var content: String
    var createdAt: Date

    init(id: UUID = UUID(), role: Role, content: String, createdAt: Date = .now) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
    }

    struct ToolEvent: Equatable {
        let name: String
        let result: String?
        var isRunning: Bool { result == nil }
    }

    static func tool(_ event: ToolEvent) -> AIChatMessage {
        AIChatMessage(role: .tool, content: event.encoded)
    }

    var toolEvent: ToolEvent? {
        guard role == .tool else { return nil }
        if content.hasPrefix("running:") { return ToolEvent(name: String(content.dropFirst(8)), result: nil) }
        guard content.hasPrefix("complete:") else { return nil }
        let parts = content.dropFirst(9).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return ToolEvent(name: String(parts.first ?? ""), result: parts.count > 1 ? String(parts[1]) : "")
    }
}

extension AIChatMessage.ToolEvent {
    var encoded: String { result.map { "complete:\(name)\n\($0)" } ?? "running:\(name)" }
}

enum AIConversationContext {
    static func build(from messages: [AIChatMessage], retrying: Bool = false, maxCharacters: Int = 2400) -> String? {
        guard maxCharacters > 0 else { return nil }
        var remaining = maxCharacters
        var lines: [String] = []
        var skipCurrentPrompt = retrying
        for message in messages.reversed() where message.role == .user || message.role == .assistant {
            if skipCurrentPrompt {
                skipCurrentPrompt = false
                if message.role == .user { continue }
            }
            let role = message.role == .user ? "User" : "Assistant"
            let prefix = "\(role): "
            guard remaining > prefix.count else { break }
            let content = String(message.content.prefix(remaining - prefix.count))
            lines.append(prefix + content)
            remaining -= prefix.count + content.count + 1
            if remaining <= 0 || lines.count == 10 { break }
        }
        let context = lines.reversed().joined(separator: "\n")
        return context.isEmpty ? nil : context
    }
}

final class AIChatStore: Sendable, AIChatStoring {
    private struct CachedThread {
        var title: String
        var updatedAt: TimeInterval
        var providerProfileID: UUID?
        var sortOrder: Double
        var messages: [AIChatMessage]
    }

    private struct Statements {
        var upsertThread: OpaquePointer?
        var deleteThread: OpaquePointer?
        var upsertMessage: OpaquePointer?
        var trimMessages: OpaquePointer?
        var deleteThreadMessages: OpaquePointer?

        mutating func finalizeAll() {
            sqlite3_finalize(upsertThread)
            sqlite3_finalize(deleteThread)
            sqlite3_finalize(upsertMessage)
            sqlite3_finalize(trimMessages)
            sqlite3_finalize(deleteThreadMessages)
            upsertThread = nil
            deleteThread = nil
            upsertMessage = nil
            trimMessages = nil
            deleteThreadMessages = nil
        }
    }

    private struct State {
        var db: OpaquePointer?
        var statements = Statements()
        var cachedThreads: [UUID: CachedThread] = [:]
        var cachedOrder: [UUID] = []
        var cacheInitialized = false
    }

    private struct SQLiteError: LocalizedError {
        let message: String
        var errorDescription: String? { "AI chat database: \(message)" }
    }

    let legacyJSONURL: URL
    let databaseURL: URL
    private let diagnostics: DiagnosticsService?
    private let lock = OSAllocatedUnfairLock<State>(uncheckedState: State())

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let orderStep: Double = 1024.0

    init(url: URL? = nil, diagnostics: DiagnosticsService? = nil) {
        let target: URL
        if let url {
            target = url
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            target = home.appendingPathComponent(".config/foundry/ai-chats.json")
        }
        self.legacyJSONURL = target
        self.databaseURL = Self.databaseURL(for: target)
        self.diagnostics = diagnostics
    }

    deinit {
        lock.withLockUnchecked { state in
            state.statements.finalizeAll()
            if let db = state.db {
                sqlite3_close(db)
                state.db = nil
            }
        }
    }

    static func databaseURL(for url: URL) -> URL {
        let ext = url.pathExtension.lowercased()
        if ext == "sqlite" || ext == "db" { return url }
        if ext.isEmpty { return url.appendingPathExtension("sqlite") }
        return url.deletingPathExtension().appendingPathExtension("sqlite")
    }

    func load() -> [AIChatThread] {
        guard case let .loaded(threads) = loadResult() else { return [] }
        return threads
    }

    func loadResult() -> AIChatLoadResult {
        lock.withLockUnchecked { state in
            let fileManager = FileManager.default
            let dbExists = fileManager.fileExists(atPath: databaseURL.path)
            if dbExists == false {
                if legacyJSONURL != databaseURL, fileManager.fileExists(atPath: legacyJSONURL.path) {
                    return migrateLegacyJSON(&state)
                }
                state.cachedThreads = [:]
                state.cachedOrder = []
                state.cacheInitialized = true
                return .loaded([])
            }
            do {
                try openIfNeeded(&state)
                if try needsLegacyMigration(state) { return migrateLegacyJSON(&state) }
                let threads = try selectAll(state.db, into: &state)
                return .loaded(threads)
            } catch {
                diagnostics?.log("Failed to load AI chats: \(error.localizedDescription)")
                return .failed
            }
        }
    }

    func loadThreadSummaries() -> [AIChatThread] {
        lock.withLockUnchecked { state in
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: databaseURL.path) == false {
                guard legacyJSONURL != databaseURL, fileManager.fileExists(atPath: legacyJSONURL.path) else { return [] }
                guard case let .loaded(migrated) = migrateLegacyJSON(&state) else { return [] }
                return migrated.map(Self.summary)
            }
            do {
                try openIfNeeded(&state)
                if try needsLegacyMigration(state) {
                    guard case let .loaded(migrated) = migrateLegacyJSON(&state) else { return [] }
                    return migrated.map(Self.summary)
                }
                return try selectThreadSummaries(state.db)
            } catch {
                diagnostics?.log("Failed to load AI chat summaries: \(error.localizedDescription)")
                return []
            }
        }
    }

    func loadMessages(for threadID: UUID) -> [AIChatMessage] {
        lock.withLockUnchecked { state in
            guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
            do {
                try openIfNeeded(&state)
                return try selectMessages(for: threadID, db: state.db)
            } catch {
                diagnostics?.log("Failed to load AI chat messages: \(error.localizedDescription)")
                return []
            }
        }
    }

    func loadAsync() async -> [AIChatThread] {
        guard case let .loaded(threads) = await loadResultAsync() else { return [] }
        return threads
    }

    func loadResultAsync() async -> AIChatLoadResult {
        await Task.detached(priority: .utility) { [self] in
            self.loadResult()
        }.value
    }

    func save(_ threads: [AIChatThread]) {
        lock.withLockUnchecked { state in
            do {
                try openIfNeeded(&state)
                if state.cacheInitialized == false {
                    _ = try selectAll(state.db, into: &state)
                }
                try writeIncremental(threads, state: &state)
            } catch {
                diagnostics?.log("Failed to save AI chats: \(error.localizedDescription)")
            }
        }
    }

    private static func summary(_ thread: AIChatThread) -> AIChatThread {
        AIChatThread(id: thread.id, title: thread.title, updatedAt: thread.updatedAt, providerProfileID: thread.providerProfileID)
    }

    /// The database file exists before the migration commits, so an interrupted migration leaves it empty beside the JSON.
    private func needsLegacyMigration(_ state: State) throws -> Bool {
        guard legacyJSONURL != databaseURL, FileManager.default.fileExists(atPath: legacyJSONURL.path) else { return false }
        return try selectThreadSummaries(state.db).isEmpty
    }

    private func migrateLegacyJSON(_ state: inout State) -> AIChatLoadResult {
        let threads: [AIChatThread]
        do {
            let data = try Data(contentsOf: legacyJSONURL)
            threads = try JSONDecoder().decode([AIChatThread].self, from: data).map { thread in
                var thread = thread
                thread.messages = compacted(thread.messages)
                return thread
            }
        } catch {
            diagnostics?.log("Failed to load AI chats: \(error.localizedDescription)")
            return .failed
        }
        do {
            try openIfNeeded(&state)
            state.cachedThreads = [:]
            state.cachedOrder = []
            state.cacheInitialized = true
            try writeIncremental(threads, state: &state)
            try? FileManager.default.removeItem(at: legacyJSONURL)
            return .loaded(threads)
        } catch {
            diagnostics?.log("Failed to migrate AI chats to SQLite: \(error.localizedDescription)")
            return .loaded(threads)
        }
    }

    private func openIfNeeded(_ state: inout State) throws {
        guard state.db == nil else { return }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw SQLiteError(message: message)
        }
        state.db = handle
        BestEffort.attempt("chmod AI chat database") {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        }
        try exec(handle, """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA secure_delete = ON;
            PRAGMA busy_timeout = 5000;
            PRAGMA temp_store = MEMORY;
            PRAGMA mmap_size = 67108864;
            PRAGMA foreign_keys = ON;
            CREATE TABLE IF NOT EXISTS threads (
                id BLOB PRIMARY KEY,
                title TEXT NOT NULL,
                updated_at REAL NOT NULL,
                provider_profile_id BLOB,
                sort_order REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_threads_sort ON threads(sort_order ASC);
            CREATE TABLE IF NOT EXISTS messages (
                thread_id BLOB NOT NULL,
                seq INTEGER NOT NULL,
                id BLOB NOT NULL,
                role INTEGER NOT NULL,
                content TEXT NOT NULL,
                created_at REAL NOT NULL,
                PRIMARY KEY (thread_id, seq),
                FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE
            ) WITHOUT ROWID;
            """)
        state.statements.upsertThread = try prepare(handle, """
            INSERT INTO threads (id, title, updated_at, provider_profile_id, sort_order) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                updated_at = excluded.updated_at,
                provider_profile_id = excluded.provider_profile_id,
                sort_order = excluded.sort_order
            """)
        state.statements.deleteThread = try prepare(handle, "DELETE FROM threads WHERE id = ?")
        state.statements.upsertMessage = try prepare(handle, """
            INSERT INTO messages (thread_id, seq, id, role, content, created_at) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(thread_id, seq) DO UPDATE SET
                id = excluded.id,
                role = excluded.role,
                content = excluded.content,
                created_at = excluded.created_at
            """)
        state.statements.trimMessages = try prepare(handle, "DELETE FROM messages WHERE thread_id = ? AND seq >= ?")
        state.statements.deleteThreadMessages = try prepare(handle, "DELETE FROM messages WHERE thread_id = ?")
    }

    private func writeIncremental(_ threads: [AIChatThread], state: inout State) throws {
        var sameOrder = threads.count == state.cachedOrder.count
        if sameOrder {
            for index in threads.indices where threads[index].id != state.cachedOrder[index] {
                sameOrder = false
                break
            }
        }

        var deletedIDs: [UUID] = []
        var sortOrders: [Double] = []
        if sameOrder == false {
            sortOrders = computeSortOrders(for: threads, cached: state.cachedThreads, previousOrder: state.cachedOrder)
            var newIDs = Set<UUID>()
            newIDs.reserveCapacity(threads.count)
            for thread in threads { newIDs.insert(thread.id) }
            for oldID in state.cachedThreads.keys where newIDs.contains(oldID) == false {
                deletedIDs.append(oldID)
            }
        }

        var hasChanges = deletedIDs.isEmpty == false
        var dirtyThreadIndices: [Int] = []
        for index in threads.indices {
            let thread = threads[index]
            guard let cached = state.cachedThreads[thread.id] else {
                hasChanges = true
                dirtyThreadIndices.append(index)
                continue
            }
            let sortOrder = sameOrder ? cached.sortOrder : sortOrders[index]
            let metadataChanged = cached.title != thread.title
                || cached.updatedAt != thread.updatedAt.timeIntervalSinceReferenceDate
                || cached.providerProfileID != thread.providerProfileID
                || cached.sortOrder != sortOrder
            let messagesIdentical = Self.messagesShareIdenticalBuffer(thread.messages, cached.messages)
            if metadataChanged || messagesIdentical == false {
                hasChanges = true
                dirtyThreadIndices.append(index)
            }
        }

        guard hasChanges else { return }

        guard let db = state.db else { return }
        var removedText = deletedIDs.isEmpty == false
        try exec(db, "BEGIN IMMEDIATE")
        do {
            for deletedID in deletedIDs {
                try bindUUID(state.statements.deleteThreadMessages, 1, deletedID)
                try stepDone(state.statements.deleteThreadMessages, db: db)
                try bindUUID(state.statements.deleteThread, 1, deletedID)
                try stepDone(state.statements.deleteThread, db: db)
            }

            for index in dirtyThreadIndices {
                let thread = threads[index]
                let cached = state.cachedThreads[thread.id]
                let sortOrder = sameOrder ? (cached?.sortOrder ?? Double(index) * Self.orderStep) : sortOrders[index]
                let updatedAt = thread.updatedAt.timeIntervalSinceReferenceDate

                let metadataChanged = cached == nil
                    || cached?.title != thread.title
                    || cached?.updatedAt != updatedAt
                    || cached?.providerProfileID != thread.providerProfileID
                    || cached?.sortOrder != sortOrder

                if metadataChanged {
                    let stmt = state.statements.upsertThread
                    sqlite3_reset(stmt)
                    try bindUUID(stmt, 1, thread.id)
                    bindText(stmt, 2, thread.title)
                    sqlite3_bind_double(stmt, 3, updatedAt)
                    if let profileID = thread.providerProfileID {
                        try bindUUID(stmt, 4, profileID)
                    } else {
                        sqlite3_bind_null(stmt, 4)
                    }
                    sqlite3_bind_double(stmt, 5, sortOrder)
                    try stepDone(stmt, db: db)
                }

                let oldMessages = cached?.messages ?? []
                if Self.messagesShareIdenticalBuffer(thread.messages, oldMessages) == false {
                    let newMessages = thread.messages
                    let sharedPrefixCount = min(oldMessages.count, newMessages.count)
                    for seq in 0..<sharedPrefixCount where newMessages[seq] != oldMessages[seq] {
                        try upsertMessage(newMessages[seq], threadID: thread.id, seq: seq, state: state, db: db)
                    }
                    if newMessages.count > oldMessages.count {
                        for seq in oldMessages.count..<newMessages.count {
                            try upsertMessage(newMessages[seq], threadID: thread.id, seq: seq, state: state, db: db)
                        }
                    } else if newMessages.count < oldMessages.count {
                        let trim = state.statements.trimMessages
                        sqlite3_reset(trim)
                        try bindUUID(trim, 1, thread.id)
                        sqlite3_bind_int(trim, 2, Int32(newMessages.count))
                        try stepDone(trim, db: db)
                        removedText = true
                    }
                }
            }
            try exec(db, "COMMIT")
        } catch {
            BestEffort.attempt("AI chat rollback") { try exec(db, "ROLLBACK") }
            throw error
        }
        if removedText {
            BestEffort.attempt("AI chat checkpoint") { try exec(db, "PRAGMA wal_checkpoint(TRUNCATE)") }
        }

        for deletedID in deletedIDs {
            state.cachedThreads.removeValue(forKey: deletedID)
        }
        for index in dirtyThreadIndices {
            let thread = threads[index]
            let sortOrder = sameOrder ? (state.cachedThreads[thread.id]?.sortOrder ?? Double(index) * Self.orderStep) : sortOrders[index]
            state.cachedThreads[thread.id] = CachedThread(
                title: thread.title,
                updatedAt: thread.updatedAt.timeIntervalSinceReferenceDate,
                providerProfileID: thread.providerProfileID,
                sortOrder: sortOrder,
                messages: thread.messages
            )
        }
        if sameOrder == false {
            state.cachedOrder = threads.map(\.id)
        }
        state.cacheInitialized = true
    }

    private func computeSortOrders(
        for threads: [AIChatThread],
        cached: [UUID: CachedThread],
        previousOrder: [UUID]
    ) -> [Double] {
        guard threads.isEmpty == false else { return [] }
        if threads.count == previousOrder.count {
            var sameOrder = true
            for index in threads.indices where threads[index].id != previousOrder[index] {
                sameOrder = false
                break
            }
            if sameOrder {
                return threads.enumerated().map { cached[$1.id]?.sortOrder ?? (Double($0) * Self.orderStep) }
            }
        }
        if threads.count >= 2,
           let nextOrder = cached[threads[1].id]?.sortOrder {
            var tailStrictlyIncreasing = true
            var previous = nextOrder
            for index in 2..<threads.count {
                guard let order = cached[threads[index].id]?.sortOrder, order > previous else {
                    tailStrictlyIncreasing = false
                    break
                }
                previous = order
            }
            if tailStrictlyIncreasing {
                var result = [Double]()
                result.reserveCapacity(threads.count)
                result.append(nextOrder - Self.orderStep)
                for index in 1..<threads.count {
                    result.append(cached[threads[index].id]!.sortOrder)
                }
                return result
            }
        }

        var nextKnownOrder = Array<Double?>(repeating: nil, count: threads.count)
        var runningNext: Double?
        for index in stride(from: threads.count - 1, through: 0, by: -1) {
            nextKnownOrder[index] = runningNext
            if let existing = cached[threads[index].id]?.sortOrder {
                runningNext = existing
            }
        }

        var orders = [Double]()
        orders.reserveCapacity(threads.count)
        var lastOrder = -Double.infinity
        var valid = true
        for index in threads.indices {
            let nextOrder = nextKnownOrder[index]
            if let existing = cached[threads[index].id]?.sortOrder,
               existing > lastOrder,
               nextOrder.map({ existing < $0 }) ?? true {
                orders.append(existing)
                lastOrder = existing
            } else if lastOrder == -Double.infinity, let nextOrder {
                let assigned = nextOrder - Self.orderStep
                orders.append(assigned)
                lastOrder = assigned
            } else if let nextOrder {
                let gap = nextOrder - lastOrder
                if gap > 1e-4 {
                    let assigned = lastOrder + gap * 0.5
                    orders.append(assigned)
                    lastOrder = assigned
                } else {
                    valid = false
                    break
                }
            } else {
                let assigned = lastOrder == -Double.infinity ? 0.0 : lastOrder + Self.orderStep
                orders.append(assigned)
                lastOrder = assigned
            }
        }
        if valid { return orders }
        return threads.indices.map { Double($0) * Self.orderStep }
    }

    private func upsertMessage(_ message: AIChatMessage, threadID: UUID, seq: Int, state: State, db: OpaquePointer?) throws {
        let stmt = state.statements.upsertMessage
        sqlite3_reset(stmt)
        try bindUUID(stmt, 1, threadID)
        sqlite3_bind_int(stmt, 2, Int32(seq))
        try bindUUID(stmt, 3, message.id)
        sqlite3_bind_int(stmt, 4, message.role.sqliteValue)
        bindText(stmt, 5, message.content)
        sqlite3_bind_double(stmt, 6, message.createdAt.timeIntervalSinceReferenceDate)
        try stepDone(stmt, db: db)
    }

    private func selectAll(_ db: OpaquePointer?, into state: inout State) throws -> [AIChatThread] {
        let threadStmt = try prepare(db, "SELECT id, title, updated_at, provider_profile_id, sort_order FROM threads ORDER BY sort_order ASC")
        defer { sqlite3_finalize(threadStmt) }

        var threads: [AIChatThread] = []
        var sortOrders: [Double] = []
        var indexByID: [UUID: Int] = [:]
        var hasToolMessage: [Bool] = []

        while try stepRow(threadStmt, db: db) {
            guard let id = readUUID(threadStmt, 0) else { continue }
            let title = readText(threadStmt, 1)
            let updatedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(threadStmt, 2))
            let profileID = readUUID(threadStmt, 3)
            let sortOrder = sqlite3_column_double(threadStmt, 4)
            indexByID[id] = threads.count
            threads.append(AIChatThread(id: id, title: title, updatedAt: updatedAt, providerProfileID: profileID, messages: []))
            sortOrders.append(sortOrder)
            hasToolMessage.append(false)
        }

        if threads.isEmpty == false {
            let msgStmt = try prepare(db, "SELECT thread_id, id, role, content, created_at FROM messages ORDER BY thread_id, seq ASC")
            defer { sqlite3_finalize(msgStmt) }

            var lastThreadID: UUID?
            var lastThreadIndex: Int = -1
            while try stepRow(msgStmt, db: db) {
                guard let threadID = readUUID(msgStmt, 0), let messageID = readUUID(msgStmt, 1) else { continue }
                let threadIndex: Int
                if threadID == lastThreadID {
                    threadIndex = lastThreadIndex
                } else if let found = indexByID[threadID] {
                    lastThreadID = threadID
                    lastThreadIndex = found
                    threadIndex = found
                } else {
                    continue
                }
                let role = AIChatMessage.Role(sqliteValue: sqlite3_column_int(msgStmt, 2))
                if role == .tool { hasToolMessage[threadIndex] = true }
                let content = readText(msgStmt, 3)
                let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(msgStmt, 4))
                threads[threadIndex].messages.append(AIChatMessage(id: messageID, role: role, content: content, createdAt: createdAt))
            }
        }

        state.cachedThreads.removeAll(keepingCapacity: true)
        state.cachedThreads.reserveCapacity(threads.count)
        state.cachedOrder.removeAll(keepingCapacity: true)
        state.cachedOrder.reserveCapacity(threads.count)
        for index in threads.indices {
            let thread = threads[index]
            if hasToolMessage[index] {
                threads[index].messages = compacted(thread.messages)
            }
            state.cachedThreads[thread.id] = CachedThread(
                title: thread.title,
                updatedAt: thread.updatedAt.timeIntervalSinceReferenceDate,
                providerProfileID: thread.providerProfileID,
                sortOrder: sortOrders[index],
                messages: thread.messages
            )
            state.cachedOrder.append(thread.id)
        }
        state.cacheInitialized = true
        return threads
    }

    private func selectThreadSummaries(_ db: OpaquePointer?) throws -> [AIChatThread] {
        let stmt = try prepare(db, "SELECT id, title, updated_at, provider_profile_id FROM threads ORDER BY sort_order ASC")
        defer { sqlite3_finalize(stmt) }
        var threads: [AIChatThread] = []
        while try stepRow(stmt, db: db) {
            guard let id = readUUID(stmt, 0) else { continue }
            threads.append(AIChatThread(
                id: id,
                title: readText(stmt, 1),
                updatedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2)),
                providerProfileID: readUUID(stmt, 3),
                messages: []
            ))
        }
        return threads
    }

    private func selectMessages(for threadID: UUID, db: OpaquePointer?) throws -> [AIChatMessage] {
        let stmt = try prepare(db, "SELECT id, role, content, created_at FROM messages WHERE thread_id = ? ORDER BY seq ASC")
        defer { sqlite3_finalize(stmt) }
        try bindUUID(stmt, 1, threadID)
        var messages: [AIChatMessage] = []
        var hasTool = false
        while try stepRow(stmt, db: db) {
            guard let id = readUUID(stmt, 0) else { continue }
            let role = AIChatMessage.Role(sqliteValue: sqlite3_column_int(stmt, 1))
            if role == .tool { hasTool = true }
            let content = readText(stmt, 2)
            let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3))
            messages.append(AIChatMessage(id: id, role: role, content: content, createdAt: createdAt))
        }
        return hasTool ? compacted(messages) : messages
    }

    private static func messagesShareIdenticalBuffer(_ lhs: [AIChatMessage], _ rhs: [AIChatMessage]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer(\.baseAddress) == rhs.withUnsafeBufferPointer(\.baseAddress)
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private func prepare(_ db: OpaquePointer?, _ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
        }
        return statement
    }

    private func stepRow(_ statement: OpaquePointer?, db: OpaquePointer?) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private func stepDone(_ statement: OpaquePointer?, db: OpaquePointer?) throws {
        let rc = sqlite3_step(statement)
        sqlite3_reset(statement)
        guard rc == SQLITE_DONE else {
            throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String) {
        value.utf8CString.withUnsafeBufferPointer { buffer in
            let length = max(buffer.count - 1, 0)
            sqlite3_bind_text(statement, index, buffer.baseAddress, Int32(length), Self.transient)
        }
    }

    private func bindUUID(_ statement: OpaquePointer?, _ index: Int32, _ uuid: UUID) throws {
        var raw = uuid.uuid
        let rc = withUnsafeBytes(of: &raw) { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, 16, Self.transient)
        }
        guard rc == SQLITE_OK else {
            throw SQLiteError(message: "Failed to bind UUID")
        }
    }

    private func readUUID(_ statement: OpaquePointer?, _ index: Int32) -> UUID? {
        guard sqlite3_column_type(statement, index) == SQLITE_BLOB,
              sqlite3_column_bytes(statement, index) == 16,
              let pointer = sqlite3_column_blob(statement, index) else { return nil }
        let raw = pointer.loadUnaligned(as: uuid_t.self)
        return UUID(uuid: raw)
    }

    private func readText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }

    private func compacted(_ messages: [AIChatMessage]) -> [AIChatMessage] {
        var result: [AIChatMessage] = []
        for message in messages {
            if message.role == .tool {
                guard let separator = message.content.firstIndex(of: ":") else { continue }
                let payload = message.content[message.content.index(after: separator)...]
                let name = payload.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
                guard name == "web_search" || name == "system_context" else { continue }
                if result.last?.role == .tool, result.last?.content == message.content { continue }
            }
            result.append(message)
        }
        return result
    }
}

final class AIChatPersistenceWriter: Sendable {
    private let store: any AIChatStoring
    private let queue = DispatchQueue(label: "com.hridya.foundry.ai-chat-writer", qos: .utility)

    init(store: any AIChatStoring) {
        self.store = store
    }

    func schedule(_ threads: [AIChatThread]) {
        let store = store
        queue.async { store.save(threads) }
    }

    func flush() {
        queue.sync {}
    }
}
