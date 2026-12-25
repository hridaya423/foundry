import SQLite3
import XCTest
@testable import Foundry

final class ClipboardHistoryStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("clip-store-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func store() -> ClipboardHistoryStore {
        ClipboardHistoryStore(directory: root.appendingPathComponent("data"), legacyURL: root.appendingPathComponent("clipboard-history.json"))
    }

    private let image = Data((0..<256).map { UInt8($0) })

    func testRoundTripKeepsOrderPayloadsAndMetadata() throws {
        let items = [
            ClipboardHistoryItem(payload: .text("hello"), sourceBundleIdentifier: "com.apple.Notes"),
            ClipboardHistoryItem(payload: .image(image), createdAt: Date(timeIntervalSinceReferenceDate: 1_000)),
            ClipboardHistoryItem(payload: .files([URL(fileURLWithPath: "/tmp/a b.txt")]), isPinned: true)
        ]
        try store().save(items)
        let reader = store()
        let loaded = try reader.load().map { item in
            var hydrated = item
            if case let .image(data) = item.payload, data.isEmpty, let bytes = try reader.imageData(signature: item.signature) {
                XCTAssertEqual(item.storedByteCount, bytes.count)
                hydrated.payload = .image(bytes)
                hydrated.storedByteCount = nil
            }
            return hydrated
        }
        XCTAssertEqual(loaded, items)
    }

    func testSaveIsIncrementalUpdatesPinsAndDropsOrphanedImages() throws {
        let store = store()
        let text = ClipboardHistoryItem(payload: .text("keep"))
        let picture = ClipboardHistoryItem(payload: .image(image))
        try store.save([picture, text])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.imagesURL.path), [picture.signature])

        var pinned = text
        pinned.isPinned = true
        try store.save([pinned])
        XCTAssertEqual(try store.load(), [pinned])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.imagesURL.path), [])
    }

    func testCopyingTheSameImageAgainKeepsItsFile() throws {
        let store = store()
        let text = ClipboardHistoryItem(payload: .text("keep"))
        try store.save([ClipboardHistoryItem(payload: .image(image)), text])
        let again = ClipboardHistoryItem(payload: .image(image))
        try store.save([again, text])
        XCTAssertEqual(try store.imageData(signature: again.signature), image)
    }

    func testImagesStayOnDiskUntilShownButCountTowardTheSizeLimit() throws {
        let store = store()
        let images = (0..<30).map { ClipboardHistoryItem(payload: .image(Data(repeating: UInt8($0), count: 64))) }
        try store.save(images)

        let loaded = try store.load()
        XCTAssertEqual(loaded.count, 30)
        for (index, item) in loaded.enumerated() {
            guard case let .image(data) = item.payload else { return XCTFail("expected image at \(index)") }
            XCTAssertTrue(data.isEmpty, "image \(index) should stay on disk")
            XCTAssertEqual(item.memoryCost, 64)
            XCTAssertEqual(try store.imageData(signature: item.signature), Data(repeating: UInt8(index), count: 64))
        }
        XCTAssertEqual(ClipboardHistoryPolicy(maxBytes: 64 * 10).bounded(loaded).count, 10)
        try store.save(loaded)
        for (index, item) in try store.load().enumerated() {
            XCTAssertEqual(try store.imageData(signature: item.signature), Data(repeating: UInt8(index), count: 64))
        }
    }

    func testLegacyArchiveMigratesOnceAndLeavesNoPlaintextCopy() throws {
        let legacy = root.appendingPathComponent("clipboard-history.json")
        let leftover = legacy.appendingPathExtension("migrated")
        let items = [ClipboardHistoryItem(payload: .text("from 1.0")), ClipboardHistoryItem(payload: .text("second"))]
        try ClipboardHistoryPersistence(url: legacy).save(items)
        try Data("old plaintext".utf8).write(to: leftover)

        XCTAssertEqual(try store().load(), items)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))

        try store().save([])
        try ClipboardHistoryPersistence(url: legacy).save(items)
        XCTAssertEqual(try store().load(), items, "an empty database re-imports only while a legacy file is present")
    }

    func testCorruptLegacyArchiveIsLeftIntact() throws {
        let legacy = root.appendingPathComponent("clipboard-history.json")
        try Data("not json".utf8).write(to: legacy)
        XCTAssertThrowsError(try store().load())
        XCTAssertEqual(try Data(contentsOf: legacy), Data("not json".utf8))
    }

    func testDatabaseAndImagesAreOwnerOnly() throws {
        let store = store()
        try store.save([ClipboardHistoryItem(payload: .image(image))])
        let permissions = { (url: URL) in (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue }
        XCTAssertEqual(try permissions(store.databaseURL), 0o600)
        XCTAssertEqual(try permissions(store.imagesURL), 0o700)
    }

    func testMigratesLegacySchemaWithoutByteCountAndAscendingPositions() throws {
        let dir = root.appendingPathComponent("data")
        let imagesDir = dir.appendingPathComponent("clipboard-images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("clipboard.sqlite")
        let imgItem = ClipboardHistoryItem(payload: .image(image))
        try image.write(to: imagesDir.appendingPathComponent(imgItem.signature))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let createSQL = """
            CREATE TABLE items (
                id TEXT PRIMARY KEY, created_at REAL NOT NULL, kind TEXT NOT NULL, text TEXT, files TEXT,
                signature TEXT NOT NULL, pinned INTEGER NOT NULL DEFAULT 0, source TEXT, position INTEGER NOT NULL
            );
            INSERT INTO items VALUES ('a', 100.0, 'text', 'newest-old', NULL, 'sig-a', 0, NULL, 0);
            INSERT INTO items VALUES ('\(imgItem.id)', 90.0, 'image', NULL, NULL, '\(imgItem.signature)', 0, NULL, 1);
            INSERT INTO items VALUES ('c', 80.0, 'text', 'oldest-old', NULL, 'sig-c', 0, NULL, 2);
            """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)

        let migrated = store()
        var loaded = try migrated.load()
        XCTAssertEqual(loaded.map(\.id), ["a", imgItem.id, "c"])
        XCTAssertEqual(loaded[1].storedByteCount, image.count)

        let brandNew = ClipboardHistoryItem(payload: .text("prepended"))
        loaded.insert(brandNew, at: 0)
        loaded.removeLast()
        try migrated.save(loaded)

        let reopened = try store().load()
        XCTAssertEqual(reopened.map(\.id), [brandNew.id, "a", imgItem.id])
        XCTAssertEqual(reopened[2].storedByteCount, image.count)
    }

    func testFastPathPrependMovePinDeleteReorderAndClear() throws {
        let store = store()
        let a = ClipboardHistoryItem(payload: .text("a"))
        let b = ClipboardHistoryItem(payload: .text("b"))
        let c = ClipboardHistoryItem(payload: .text("c"))
        let d = ClipboardHistoryItem(payload: .text("d"))
        try store.save([a, b, c])
        XCTAssertEqual(try self.store().load().map(\.id), [a.id, b.id, c.id])

        // Prepend 1 + prune tail
        try store.save([d, a, b])
        XCTAssertEqual(try self.store().load().map(\.id), [d.id, a.id, b.id])

        // Move existing to front + toggle pin
        var bPinned = b
        bPinned.isPinned = true
        try store.save([bPinned, d, a])
        let afterMove = try self.store().load()
        XCTAssertEqual(afterMove.map(\.id), [b.id, d.id, a.id])
        XCTAssertTrue(afterMove[0].isPinned)

        // Toggle pin in middle
        var dPinned = d
        dPinned.isPinned = true
        try store.save([bPinned, dPinned, a])
        let afterPin = try self.store().load()
        XCTAssertEqual(afterPin.map(\.isPinned), [true, true, false])

        // Delete middle + prepend batch
        let e = ClipboardHistoryItem(payload: .text("e"))
        let f = ClipboardHistoryItem(payload: .text("f"))
        try store.save([f, e, bPinned, a])
        XCTAssertEqual(try self.store().load().map(\.id), [f.id, e.id, b.id, a.id])

        // Arbitrary reorder (fallback path)
        try store.save([a, f, bPinned, e])
        XCTAssertEqual(try self.store().load().map(\.id), [a.id, f.id, b.id, e.id])

        // Clear all
        try store.save([])
        XCTAssertTrue(try self.store().load().isEmpty)
    }

    func testPersistsByteCountInDatabaseAndReadsImagesLockFree() throws {
        let store = store()
        let picture = ClipboardHistoryItem(payload: .image(image))
        try store.save([picture])
        XCTAssertEqual(try store.imageData(signature: picture.signature), image)

        // Removing the backing file proves `load()` uses the persisted `byte_count` column.
        try FileManager.default.removeItem(at: store.imagesURL.appendingPathComponent(picture.signature))
        let reloaded = try self.store().load()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded[0].storedByteCount, image.count)
    }
}
