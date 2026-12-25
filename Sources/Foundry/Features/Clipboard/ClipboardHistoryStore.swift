import Foundation
import FoundryServices
import SQLite3
import os

final class ClipboardHistoryStore: ClipboardHistoryPersisting, Sendable {
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/foundry")
    }

    let databaseURL: URL
    let imagesURL: URL
    private let legacyURL: URL

    private struct StoredEntry {
        var id: String
        var pinned: Bool
        var position: Int64
        var signature: String
        var isImage: Bool
    }

    private struct DBState {
        var handle: OpaquePointer?
        var insertStmt: OpaquePointer?
        var updateStmt: OpaquePointer?
        var deleteStmt: OpaquePointer?
        var dataVersionStmt: OpaquePointer?
        var rowsByID: [String: StoredEntry]?
        /// Stored oldest-to-newest (`position DESC`), active slice is `head..<reversedOrdered.count`.
        var reversedOrdered: [StoredEntry] = []
        var head: Int = 0
        var imageSignatureCounts: [String: Int] = [:]
        var lastDataVersion: Int64?

        var orderedCount: Int { reversedOrdered.count - head }
        var minPosition: Int64 { orderedCount > 0 ? reversedOrdered[reversedOrdered.count - 1].position : 0 }

        func orderedEntry(at logicalIndex: Int) -> StoredEntry {
            reversedOrdered[reversedOrdered.count - 1 - logicalIndex]
        }

        mutating func invalidateCache() {
            rowsByID = nil
            reversedOrdered.removeAll(keepingCapacity: false)
            head = 0
            imageSignatureCounts.removeAll(keepingCapacity: false)
            lastDataVersion = nil
        }

        mutating func compactIfNeeded() {
            guard head >= 256, head * 2 >= reversedOrdered.count else { return }
            reversedOrdered.removeFirst(head)
            head = 0
        }

        mutating func close() {
            sqlite3_finalize(insertStmt); insertStmt = nil
            sqlite3_finalize(updateStmt); updateStmt = nil
            sqlite3_finalize(deleteStmt); deleteStmt = nil
            sqlite3_finalize(dataVersionStmt); dataVersionStmt = nil
            sqlite3_close(handle); handle = nil
            invalidateCache()
        }
    }

    /// The SQLite handle and prepared/index cache live inside the lock.
    private let lock = OSAllocatedUnfairLock<DBState>(uncheckedState: DBState())

    init(
        directory: URL = ClipboardHistoryStore.defaultDirectory,
        legacyURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/foundry/clipboard-history.json")
    ) {
        databaseURL = directory.appendingPathComponent("clipboard.sqlite")
        imagesURL = directory.appendingPathComponent("clipboard-images", isDirectory: true)
        self.legacyURL = legacyURL
    }

    deinit { lock.withLockUnchecked { $0.close() } }

    func load() throws -> [ClipboardHistoryItem] {
        try lock.withLockUnchecked { state in
            try openIfNeeded(&state)
            var items = try selectAll(&state)
            if items.isEmpty, FileManager.default.fileExists(atPath: legacyURL.path) {
                let legacy: [ClipboardHistoryItem]
                do { legacy = try JSONDecoder().decode([ClipboardHistoryItem].self, from: Data(contentsOf: legacyURL)) }
                catch { throw ClipboardHistoryPersistenceError.corruptArchive(error) }
                try write(legacy, state: &state)
                try FileManager.default.removeItem(at: legacyURL)
                items = try selectAll(&state)
            }
            try? FileManager.default.removeItem(at: legacyURL.appendingPathExtension("migrated"))
            return items
        }
    }

    func save(_ items: [ClipboardHistoryItem]) throws {
        try lock.withLockUnchecked { state in
            do {
                try openIfNeeded(&state)
                try write(items, state: &state)
            } catch let error as ClipboardHistoryPersistenceError {
                throw error
            } catch {
                throw ClipboardHistoryPersistenceError.writeFailed(error)
            }
        }
    }

    private struct SQLiteError: LocalizedError {
        let message: String
        var errorDescription: String? { "Clipboard database: \(message)" }
    }

    private func openIfNeeded(_ state: inout DBState) throws {
        guard state.handle == nil else { return }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: imagesURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw ClipboardHistoryPersistenceError.corruptArchive(SQLiteError(message: message))
        }
        state.handle = handle
        BestEffort.attempt("chmod clipboard database") {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        }
        try exec(handle, """
            PRAGMA journal_mode=WAL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS items (
                id TEXT PRIMARY KEY, created_at REAL NOT NULL, kind TEXT NOT NULL, text TEXT, files TEXT,
                signature TEXT NOT NULL, pinned INTEGER NOT NULL DEFAULT 0, source TEXT, position INTEGER NOT NULL,
                byte_count INTEGER
            );
            """)
        try migrateByteCountColumnIfNeeded(handle)
        try exec(handle, "CREATE INDEX IF NOT EXISTS idx_items_position ON items(position);")
        state.insertStmt = try prepare(handle, """
            INSERT INTO items (id, created_at, kind, text, files, signature, pinned, source, position, byte_count)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        state.updateStmt = try prepare(handle, "UPDATE items SET pinned = ?, position = ? WHERE id = ?")
        state.deleteStmt = try prepare(handle, "DELETE FROM items WHERE id = ?")
        state.dataVersionStmt = try prepare(handle, "PRAGMA data_version")
    }

    private func migrateByteCountColumnIfNeeded(_ db: OpaquePointer?) throws {
        let statement = try prepare(db, "PRAGMA table_info(items)")
        defer { sqlite3_finalize(statement) }
        var hasByteCount = false
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == "byte_count" {
                hasByteCount = true
                break
            }
        }
        if !hasByteCount {
            try exec(db, "ALTER TABLE items ADD COLUMN byte_count INTEGER")
        }
    }

    private func readDataVersion(_ state: DBState) throws -> Int64 {
        guard let stmt = state.dataVersionStmt else { return 0 }
        sqlite3_reset(stmt)
        defer { sqlite3_reset(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw SQLiteError(message: String(cString: sqlite3_errmsg(state.handle)))
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteError(message: String(cString: sqlite3_errmsg(db))) }
    }

    private func prepare(_ db: OpaquePointer?, _ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw SQLiteError(message: String(cString: sqlite3_errmsg(db))) }
        return statement
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bind(_ statement: OpaquePointer?, _ index: Int32, _ text: String?) {
        if let text { sqlite3_bind_text(statement, index, text, -1, Self.transient) } else { sqlite3_bind_null(statement, index) }
    }

    private func loadIndexCache(_ state: inout DBState) throws {
        let db = state.handle
        let statement = try prepare(db, "SELECT id, pinned, position, signature, kind FROM items ORDER BY position")
        defer { sqlite3_finalize(statement) }
        var ascending: [StoredEntry] = []
        var byID: [String: StoredEntry] = [:]
        var imageCounts: [String: Int] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(statement, 0),
                  let sigPtr = sqlite3_column_text(statement, 3),
                  let kindPtr = sqlite3_column_text(statement, 4) else { continue }
            let id = String(cString: idPtr)
            let sig = String(cString: sigPtr)
            let isImage = String(cString: kindPtr) == "image"
            let entry = StoredEntry(
                id: id,
                pinned: sqlite3_column_int(statement, 1) != 0,
                position: sqlite3_column_int64(statement, 2),
                signature: sig,
                isImage: isImage
            )
            ascending.append(entry)
            byID[id] = entry
            if isImage { imageCounts[sig, default: 0] += 1 }
        }
        state.rowsByID = byID
        state.reversedOrdered = ascending.reversed()
        state.head = 0
        state.imageSignatureCounts = imageCounts
    }

    private struct FastPlan {
        var prepended: [ClipboardHistoryItem] = []
        var movedToFront: ClipboardHistoryItem?
        var pinUpdates: [(logicalIndex: Int, id: String, pinned: Bool, position: Int64)] = []
        var deletedLogicalIndices: [Int] = []
    }

    private func planFastDiff(_ items: [ClipboardHistoryItem], state: DBState) -> FastPlan? {
        guard let rowsByID = state.rowsByID, state.orderedCount > 0 else { return nil }
        guard state.minPosition > Int64.min + Int64(items.count) + 16 else { return nil }
        let n = state.orderedCount
        let m = items.count
        let lastPhys = state.reversedOrdered.count - 1
        return items.withUnsafeBufferPointer { itemsBuf in
            state.reversedOrdered.withUnsafeBufferPointer { revBuf in
                var plan = FastPlan()
                var i = 0
                var j = 0
                var movedID: String?
                var movedMatched = false

                while i < m && j < n {
                    let phys = lastPhys - j
                    if let movedID, revBuf[phys].id == movedID {
                        movedMatched = true
                        j += 1
                        continue
                    }
                    if itemsBuf[i].id == revBuf[phys].id {
                        if itemsBuf[i].isPinned != revBuf[phys].pinned {
                            plan.pinUpdates.append((j, itemsBuf[i].id, itemsBuf[i].isPinned, revBuf[phys].position))
                        }
                        i += 1
                        j += 1
                        continue
                    }
                    if j == 0 {
                        if rowsByID[itemsBuf[i].id] == nil {
                            plan.prepended.append(itemsBuf[i])
                            i += 1
                            continue
                        }
                        if i == 0, plan.movedToFront == nil, m > 1, itemsBuf[1].id == revBuf[phys].id {
                            plan.movedToFront = itemsBuf[i]
                            movedID = itemsBuf[i].id
                            i += 1
                            continue
                        }
                    }
                    if let stored = rowsByID[itemsBuf[i].id], stored.position > revBuf[phys].position {
                        plan.deletedLogicalIndices.append(j)
                        j += 1
                        continue
                    }
                    return nil
                }

                if i < m {
                    // Remaining items can only be prepended if no existing row was matched yet (all old rows deleted).
                    guard j == 0 else { return nil }
                    while i < m {
                        guard rowsByID[itemsBuf[i].id] == nil else { return nil }
                        plan.prepended.append(itemsBuf[i])
                        i += 1
                    }
                }
                while j < n {
                    let phys = lastPhys - j
                    if let movedID, revBuf[phys].id == movedID {
                        movedMatched = true
                    } else {
                        plan.deletedLogicalIndices.append(j)
                    }
                    j += 1
                }
                if movedID != nil, !movedMatched { return nil }
                if plan.prepended.count > 1 {
                    var seen = Set<String>(minimumCapacity: plan.prepended.count)
                    for item in plan.prepended where !seen.insert(item.id).inserted { return nil }
                }
                return plan
            }
        }
    }

    private func insertRow(_ item: ClipboardHistoryItem, position: Int64, state: DBState, encoder: JSONEncoder) throws {
        let db = state.handle
        let stmt = state.insertStmt
        var kind = "text", text: String?, files: String?
        var byteCount: Int64?
        switch item.payload {
        case let .text(value):
            text = value
        case let .files(urls):
            kind = "files"
            files = String(decoding: try encoder.encode(urls.map(\.path)), as: UTF8.self)
        case let .image(data):
            kind = "image"
            let file = imagesURL.appendingPathComponent(item.signature)
            if data.isEmpty == false {
                if FileManager.default.fileExists(atPath: file.path) == false {
                    try data.write(to: file, options: [.atomic])
                    BestEffort.attempt("chmod clipboard image") {
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                    }
                }
                byteCount = Int64(data.count)
            } else if let stored = item.storedByteCount {
                byteCount = Int64(stored)
            } else if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int {
                byteCount = Int64(size)
            }
        }
        sqlite3_reset(stmt)
        bind(stmt, 1, item.id)
        sqlite3_bind_double(stmt, 2, item.createdAt.timeIntervalSinceReferenceDate)
        bind(stmt, 3, kind)
        bind(stmt, 4, text)
        bind(stmt, 5, files)
        bind(stmt, 6, item.signature)
        sqlite3_bind_int(stmt, 7, item.isPinned ? 1 : 0)
        bind(stmt, 8, item.sourceBundleIdentifier)
        sqlite3_bind_int64(stmt, 9, position)
        if let byteCount {
            sqlite3_bind_int64(stmt, 10, byteCount)
        } else {
            sqlite3_bind_null(stmt, 10)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteError(message: String(cString: sqlite3_errmsg(db))) }
    }

    private func updateRow(id: String, pinned: Bool, position: Int64, state: DBState) throws {
        let stmt = state.updateStmt
        sqlite3_reset(stmt)
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
        sqlite3_bind_int64(stmt, 2, position)
        bind(stmt, 3, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteError(message: String(cString: sqlite3_errmsg(state.handle))) }
    }

    private func deleteRow(id: String, state: DBState) throws {
        let stmt = state.deleteStmt
        sqlite3_reset(stmt)
        bind(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteError(message: String(cString: sqlite3_errmsg(state.handle))) }
    }

    private func write(_ items: [ClipboardHistoryItem], state: inout DBState) throws {
        let db = state.handle
        try exec(db, "BEGIN IMMEDIATE")
        var orphanSignatures: [String] = []
        var clearAllImages = false
        do {
            let version = try readDataVersion(state)
            if state.rowsByID == nil || state.lastDataVersion != version {
                try loadIndexCache(&state)
                state.lastDataVersion = version
            }

            if items.isEmpty {
                if state.orderedCount > 0 {
                    try exec(db, "DELETE FROM items")
                    clearAllImages = true
                }
                try exec(db, "COMMIT")
                state.rowsByID = [:]
                state.reversedOrdered.removeAll(keepingCapacity: false)
                state.head = 0
                state.imageSignatureCounts.removeAll(keepingCapacity: false)
            } else if let plan = planFastDiff(items, state: state) {
                let encoder = JSONEncoder()
                var nextMinPos = state.minPosition
                var newEntries: [StoredEntry] = []
                newEntries.reserveCapacity(plan.prepended.count)
                if !plan.prepended.isEmpty {
                    let basePos = nextMinPos - Int64(plan.prepended.count)
                    nextMinPos = basePos
                    for (offset, item) in plan.prepended.enumerated() {
                        let pos = basePos + Int64(offset)
                        try insertRow(item, position: pos, state: state, encoder: encoder)
                        let isImage: Bool
                        if case .image = item.payload { isImage = true } else { isImage = false }
                        newEntries.append(StoredEntry(id: item.id, pinned: item.isPinned, position: pos, signature: item.signature, isImage: isImage))
                    }
                }
                var movedNewPos: Int64?
                if let moved = plan.movedToFront {
                    let pos = nextMinPos - 1
                    nextMinPos = pos
                    movedNewPos = pos
                    try updateRow(id: moved.id, pinned: moved.isPinned, position: pos, state: state)
                }
                for update in plan.pinUpdates {
                    try updateRow(id: update.id, pinned: update.pinned, position: update.position, state: state)
                }
                var deletedEntries: [StoredEntry] = []
                deletedEntries.reserveCapacity(plan.deletedLogicalIndices.count)
                for logicalIdx in plan.deletedLogicalIndices {
                    let entry = state.orderedEntry(at: logicalIdx)
                    deletedEntries.append(entry)
                    try deleteRow(id: entry.id, state: state)
                }
                try exec(db, "COMMIT")

                // Apply committed delta to in-memory cache.
                for update in plan.pinUpdates {
                    let phys = state.reversedOrdered.count - 1 - update.logicalIndex
                    state.reversedOrdered[phys].pinned = update.pinned
                    state.rowsByID?[update.id]?.pinned = update.pinned
                }
                if !plan.deletedLogicalIndices.isEmpty {
                    let n = state.orderedCount
                    let k = plan.deletedLogicalIndices.count
                    let isSuffixDelete = plan.deletedLogicalIndices[0] == n - k
                    if isSuffixDelete {
                        state.head += k
                    } else {
                        // Logical indices are ascending, so physical indices are descending.
                        let base = state.reversedOrdered.count - 1
                        for logicalIdx in plan.deletedLogicalIndices {
                            state.reversedOrdered.remove(at: base - logicalIdx)
                        }
                    }
                    for entry in deletedEntries {
                        state.rowsByID?.removeValue(forKey: entry.id)
                        if entry.isImage {
                            let remaining = (state.imageSignatureCounts[entry.signature] ?? 1) - 1
                            if remaining <= 0 {
                                state.imageSignatureCounts.removeValue(forKey: entry.signature)
                                orphanSignatures.append(entry.signature)
                            } else {
                                state.imageSignatureCounts[entry.signature] = remaining
                            }
                        }
                    }
                }
                if let moved = plan.movedToFront, let newPos = movedNewPos {
                    if let phys = state.reversedOrdered[state.head...].firstIndex(where: { $0.id == moved.id }) {
                        var entry = state.reversedOrdered.remove(at: phys)
                        entry.pinned = moved.isPinned
                        entry.position = newPos
                        state.reversedOrdered.append(entry)
                        state.rowsByID?[moved.id] = entry
                    }
                }
                for entry in newEntries.reversed() {
                    state.reversedOrdered.append(entry)
                    state.rowsByID?[entry.id] = entry
                    if entry.isImage { state.imageSignatureCounts[entry.signature, default: 0] += 1 }
                }
                state.compactIfNeeded()
            } else {
                // General fallback: initial bulk load, arbitrary reorder, or middle insert.
                let existing = state.rowsByID ?? [:]
                let encoder = JSONEncoder()
                var keptIDs = Set<String>(minimumCapacity: items.count)
                var newAscending: [StoredEntry] = []
                newAscending.reserveCapacity(items.count)
                var newByID: [String: StoredEntry] = Dictionary(minimumCapacity: items.count)
                var newImageCounts: [String: Int] = [:]

                for (index, item) in items.enumerated() {
                    let pos = Int64(index)
                    let isImage: Bool
                    if case .image = item.payload { isImage = true } else { isImage = false }
                    keptIDs.insert(item.id)
                    if let stored = existing[item.id] {
                        if stored.pinned != item.isPinned || stored.position != pos {
                            try updateRow(id: item.id, pinned: item.isPinned, position: pos, state: state)
                        }
                    } else {
                        try insertRow(item, position: pos, state: state, encoder: encoder)
                    }
                    let entry = StoredEntry(id: item.id, pinned: item.isPinned, position: pos, signature: item.signature, isImage: isImage)
                    newAscending.append(entry)
                    newByID[item.id] = entry
                    if isImage { newImageCounts[item.signature, default: 0] += 1 }
                }
                for (id, entry) in existing where !keptIDs.contains(id) {
                    try deleteRow(id: id, state: state)
                    if entry.isImage, newImageCounts[entry.signature] == nil {
                        orphanSignatures.append(entry.signature)
                    }
                }
                try exec(db, "COMMIT")
                state.rowsByID = newByID
                state.reversedOrdered = newAscending.reversed()
                state.head = 0
                state.imageSignatureCounts = newImageCounts
            }
        } catch {
            BestEffort.attempt("clipboard history rollback") { try exec(db, "ROLLBACK") }
            state.invalidateCache()
            throw error
        }
        if clearAllImages {
            removeOrphanedImages(keeping: [])
        } else if !orphanSignatures.isEmpty {
            for signature in orphanSignatures where state.imageSignatureCounts[signature] == nil {
                try? FileManager.default.removeItem(at: imagesURL.appendingPathComponent(signature))
            }
        }
    }

    /// Image bytes live on disk, keyed by content signature — content-addressed
    /// atomic writes let readers hydrate without contending on the SQLite mutex.
    func imageData(signature: String) throws -> Data? {
        let file = imagesURL.appendingPathComponent(signature)
        return BestEffort.attempt("read clipboard image") {
            try Data(contentsOf: file)
        }
    }

    private func removeOrphanedImages(keeping signatures: Set<String>) {
        let files = FileManager.default.contentsOfDirectoryIfPresent(atPath: imagesURL.path) ?? []
        for name in files where signatures.contains(name) == false {
            try? FileManager.default.removeItem(at: imagesURL.appendingPathComponent(name))
        }
    }

    private func selectAll(_ state: inout DBState) throws -> [ClipboardHistoryItem] {
        let db = state.handle
        let statement = try prepare(db, """
            SELECT id, created_at, kind, text, files, signature, pinned, source, position, byte_count
            FROM items ORDER BY position
            """)
        defer { sqlite3_finalize(statement) }
        func column(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        let decoder = JSONDecoder()
        var items: [ClipboardHistoryItem] = []
        var ascending: [StoredEntry] = []
        var byID: [String: StoredEntry] = [:]
        var imageCounts: [String: Int] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = column(0), let kind = column(2), let signature = column(5) else { continue }
            let payload: ClipboardPayload
            var storedByteCount: Int?
            let isImage: Bool
            switch kind {
            case "text":
                payload = .text(column(3) ?? "")
                isImage = false
            case "files":
                let paths = BestEffort.attempt("decode clipboard file paths") {
                    try decoder.decode([String].self, from: Data((column(4) ?? "[]").utf8))
                } ?? []
                payload = .files(paths.map { URL(fileURLWithPath: $0) })
                isImage = false
            default:
                payload = .image(Data())
                isImage = true
                if sqlite3_column_type(statement, 9) != SQLITE_NULL {
                    storedByteCount = Int(sqlite3_column_int64(statement, 9))
                } else {
                    storedByteCount = (try? FileManager.default.attributesOfItem(
                        atPath: imagesURL.appendingPathComponent(signature).path))?[.size] as? Int
                }
            }
            let pinned = sqlite3_column_int(statement, 6) != 0
            let position = sqlite3_column_int64(statement, 8)
            items.append(ClipboardHistoryItem(
                id: id,
                payload: payload,
                createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 1)),
                sourceBundleIdentifier: column(7),
                isPinned: pinned,
                signature: signature,
                storedByteCount: storedByteCount
            ))
            let entry = StoredEntry(id: id, pinned: pinned, position: position, signature: signature, isImage: isImage)
            ascending.append(entry)
            byID[id] = entry
            if isImage { imageCounts[signature, default: 0] += 1 }
        }
        state.rowsByID = byID
        state.reversedOrdered = ascending.reversed()
        state.head = 0
        state.imageSignatureCounts = imageCounts
        state.lastDataVersion = try readDataVersion(state)
        return items
    }
}
