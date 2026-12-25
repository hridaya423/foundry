import os
import Foundation
import FoundryServices
import XCTest
@testable import Foundry

final class LibraryPersistenceTests: XCTestCase {
    func testFileSnippetStoreRoundTripsThroughAnInjectedURL() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("foundry-snippets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = FileSnippetStore(url: url)
        let snippet = StoredSnippet(title: "Example", content: "echo hello", keyword: "ex")

        if case .failure = store.save([snippet]) {
            XCTFail("Expected snippet save to succeed")
        }
        XCTAssertEqual(store.load(), [snippet])
    }

    func testCorruptSnippetFileIsSetAsideBeforeTheNextSave() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-snippets-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("snippets.json")
        let data = Data("not json".utf8)
        try data.write(to: url)
        let store = FileSnippetStore(url: url)

        XCTAssertTrue(store.load().isEmpty)
        if case .failure = store.save([StoredSnippet(title: "New", content: "fresh")]) { XCTFail("Expected the save to succeed") }

        let asides = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("snippets.json.corrupt-") }
        XCTAssertEqual(asides.count, 1)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(XCTUnwrap(asides.first))), data)
        XCTAssertEqual(store.load().map(\.title), ["New"])
    }

    @MainActor func testSnippetKeywordIsTrimmedBeforeSaving() {
        let store = InMemorySnippetStore()
        let state = SnippetState(store: store)
        state.load()
        state.newSnippet()
        state.updateSelected(title: "Example", content: "body", keyword: "  ex  ", tags: [])
        XCTAssertEqual(state.selectedItem?.keyword, "ex")
    }

    @MainActor func testResetFlushesPendingSnippetEditsBeforeReloading() {
        let store = InMemorySnippetStore()
        let state = SnippetState(store: store)
        state.load()
        state.newSnippet()
        state.updateSelected(title: "Example", content: "latest", keyword: "ex", tags: [])

        state.reset()

        XCTAssertEqual(state.items.first?.content, "latest")
        XCTAssertEqual(store.snippets.first?.content, "latest")
    }

    @MainActor func testReloadInvalidatesVisibleSnippetCache() {
        let store = InMemorySnippetStore()
        let state = SnippetState(store: store)
        state.load()
        _ = state.visibleItems

        let replacement = StoredSnippet(title: "Reloaded")
        store.snippets = [replacement]
        state.load()

        XCTAssertEqual(state.visibleItems, [replacement])
    }

    @MainActor func testRemovingSelectedSnippetRepairsCachedSelection() {
        let store = InMemorySnippetStore()
        store.snippets = [StoredSnippet(title: "First"), StoredSnippet(title: "Second")]
        let state = SnippetState(store: store)
        state.load()
        state.select(id: state.visibleItems[0].id)

        state.removeSelected()

        XCTAssertEqual(state.selectedID, state.visibleItems.first?.id)
    }

    func testLegacySnippetFileWithoutUsageFieldsStillDecodes() throws {
        let legacy = """
        [{"id":"a","title":"Sig","content":"Best,\\nH","keyword":"sig","tags":[],"isPinned":false,"updatedAt":0}]
        """.data(using: .utf8)!

        let snippets = try JSONDecoder().decode([StoredSnippet].self, from: legacy)

        XCTAssertEqual(snippets.count, 1)
        XCTAssertEqual(snippets[0].useCount, 0)
        XCTAssertNil(snippets[0].lastUsedAt)
    }

    @MainActor func testCopyingSnippetRecordsUsage() {
        let store = InMemorySnippetStore()
        store.snippets = [StoredSnippet(title: "Sig", content: "body")]
        let state = SnippetState(store: store)
        state.load()

        state.copySelected()

        XCTAssertEqual(state.items.first?.useCount, 1)
        XCTAssertNotNil(state.items.first?.lastUsedAt)
    }

    func testSnippetExpansionConfigKeepsCustomDelimitersAndDropsInvalid() {
        var config = SnippetExpansionConfig()
        config.delimiters = [" ", ";", "", " ", "toolong!"]

        let normalized = config.normalized

        XCTAssertEqual(normalized.delimiters, [" ", ";"])
    }

    func testSnippetExpansionConfigDefaultsDelimitersWhenAbsent() throws {
        let decoded = try JSONDecoder().decode(SnippetExpansionConfig.self, from: Data("{\"isEnabled\":true}".utf8))
        XCTAssertEqual(decoded.delimiters, SnippetExpansionConfig.defaultDelimiters)
    }

    func testFileSnippetStoreSidecarPersistsUsageWithoutRewritingBaseFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("snippets.json")
        let store = FileSnippetStore(url: url)
        let first = StoredSnippet(id: "s1", title: "Sig", content: "Best")
        let second = StoredSnippet(id: "s2", title: "Addr", content: "123 Main")
        if case .failure = store.save([first, second]) { XCTFail("Expected initial save to succeed") }

        let beforeAttrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let beforeInode = beforeAttrs[.systemFileNumber] as? UInt64
        let beforeMtime = beforeAttrs[.modificationDate] as? Date

        // 1) Direct recordUse writes only the sidecar
        if case .failure = store.recordUse(snippetID: "s1") { XCTFail("Expected recordUse to succeed") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.usageSidecarURL.path))

        // 2) Usage-only save (like SnippetExpansionService's load -> recordUse -> save) also stays on sidecar
        var loaded = store.load()
        XCTAssertEqual(loaded[0].useCount, 1)
        XCTAssertNotNil(loaded[0].lastUsedAt)
        loaded[1].recordUse()
        if case .failure = store.save(loaded) { XCTFail("Expected usage-only save to succeed") }

        let afterAttrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(afterAttrs[.systemFileNumber] as? UInt64, beforeInode)
        XCTAssertEqual(afterAttrs[.modificationDate] as? Date, beforeMtime)

        // Fresh store instance sees merged usage from disk
        let freshStore = FileSnippetStore(url: url)
        let freshLoaded = freshStore.load()
        XCTAssertEqual(freshLoaded.map(\.useCount), [1, 1])
        XCTAssertNotNil(freshLoaded[0].lastUsedAt)
        XCTAssertNotNil(freshLoaded[1].lastUsedAt)
    }

    func testFileSnippetStoreExternalReplacementIgnoresStaleSidecar() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-sidecar-ext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("snippets.json")
        let store = FileSnippetStore(url: url)
        _ = store.save([StoredSnippet(id: "s1", title: "Old", content: "v1")])
        _ = store.recordUse(snippetID: "s1")
        XCTAssertEqual(store.load().first?.useCount, 1)

        // Externally replace snippets.json (new inode via atomic write) with different snippets
        let replacement = [StoredSnippet(id: "s2", title: "Restored", content: "v2", useCount: 0)]
        try JSONEncoder().encode(replacement).write(to: url, options: .atomic)

        let loaded = store.load()
        XCTAssertEqual(loaded.map(\.id), ["s2"])
        XCTAssertEqual(loaded.first?.useCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.usageSidecarURL.path))
    }

    func testFileSnippetStoreCorruptBaseRemovesSidecar() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-sidecar-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("snippets.json")
        let store = FileSnippetStore(url: url)
        _ = store.save([StoredSnippet(id: "s1", title: "One", content: "body")])
        _ = store.recordUse(snippetID: "s1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.usageSidecarURL.path))

        try Data("corrupt json".utf8).write(to: url, options: .atomic)
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.usageSidecarURL.path))
    }

    func testFileSnippetStoreCompactsSidecarPastThreshold() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-sidecar-compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("snippets.json")
        let store = FileSnippetStore(url: url)
        _ = store.save([StoredSnippet(id: "snippet-compaction-target", title: "Hot", content: "text")])

        // Each JSONL line is ~75-95 bytes; 900 appends pushes past 64 KB and triggers compaction
        for _ in 0..<900 {
            if case .failure(let error) = store.recordUse(snippetID: "snippet-compaction-target") {
                XCTFail("recordUse failed: \(error)")
                break
            }
        }

        let reloaded = FileSnippetStore(url: url).load()
        XCTAssertEqual(reloaded.first?.useCount, 900)
        let sidecarSize = (try? FileManager.default.attributesOfItem(atPath: store.usageSidecarURL.path)[.size] as? Int) ?? 0
        XCTAssertLessThan(sidecarSize, Int(FileSnippetStore.sidecarCompactionThreshold))
    }

    func testImportSnippetsActionMergeDeduplicates2000ItemsInExactOrder() throws {
        let existing = (0..<500).map { i in StoredSnippet(id: "ex-\(i)", title: "Title \(i)", content: "Body \(i)") }
        var rawItems: [[String: String]] = []
        rawItems.reserveCapacity(2_000)
        for i in 0..<2_000 {
            if i % 5 == 0 {
                // Duplicate of existing
                rawItems.append(["name": "Title \(i % 500)", "text": "Body \(i % 500)"])
            } else if i % 7 == 0 {
                // Duplicate within incoming batch
                rawItems.append(["name": "New 1", "text": "Content 1"])
            } else if i == 3 {
                rawItems.append(["name": "   ", "text": "blank title"])
            } else {
                rawItems.append(["name": "New \(i)", "text": "Content \(i)", "keyword": "kw\(i)"])
            }
        }
        let data = try JSONSerialization.data(withJSONObject: rawItems)

        let merged = try ImportSnippetsAction.merge(importedData: data, into: existing)

        // Compare against reference O(N*M) behavior
        var refSnippets = existing
        var refAdded = 0
        var refSkipped = 0
        for item in rawItems {
            let title = (item["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let content = (item["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !content.isEmpty else { refSkipped += 1; continue }
            if refSnippets.contains(where: { $0.title == title && $0.content == content }) {
                refSkipped += 1
                continue
            }
            refSnippets.insert(StoredSnippet(title: title, content: content, keyword: item["keyword"] ?? ""), at: 0)
            refAdded += 1
        }

        XCTAssertEqual(merged.added, refAdded)
        XCTAssertEqual(merged.skipped, refSkipped)
        XCTAssertEqual(merged.snippets.map(\.title), refSnippets.map(\.title))
        XCTAssertEqual(merged.snippets.map(\.content), refSnippets.map(\.content))
    }

    @MainActor func testCopySnippetActionUsesRecordUseWithoutDoubleLoad() async {
        let store = CountingSnippetStore(snippets: [StoredSnippet(id: "s1", title: "One", content: "Hello")])
        let runner = ActionRunner.isolated(diagnostics: DiagnosticsService(), snippetStore: store)
        let action = CommandAction(id: "copy", title: "Copy", behavior: CopySnippetAction(id: "s1"))

        _ = await runner.execute(CommandExecutionRequest(commandID: "copy", action: action)) { _ in }

        XCTAssertEqual(store.loadCount, 1)
        XCTAssertEqual(store.recordUseCount, 1)
        XCTAssertEqual(store.snippets.first?.useCount, 1)
    }
}

private final class CountingSnippetStore: SnippetStore, Sendable {
    let url = URL(fileURLWithPath: "/tmp/counting-snippets.json")
    private let state: OSAllocatedUnfairLock<(snippets: [StoredSnippet], loads: Int, recordUses: Int)>

    init(snippets: [StoredSnippet]) {
        state = OSAllocatedUnfairLock(initialState: (snippets, 0, 0))
    }

    var snippets: [StoredSnippet] { state.withLock { $0.snippets } }
    var loadCount: Int { state.withLock { $0.loads } }
    var recordUseCount: Int { state.withLock { $0.recordUses } }

    func load() -> [StoredSnippet] {
        state.withLock {
            $0.loads += 1
            return $0.snippets
        }
    }

    @discardableResult
    func save(_ snippets: [StoredSnippet]) -> Result<Void, Error> {
        state.withLock { $0.snippets = snippets }
        return .success(())
    }

    @discardableResult
    func recordUse(snippetID: String) -> Result<Void, Error> {
        state.withLock {
            $0.recordUses += 1
            if let idx = $0.snippets.firstIndex(where: { $0.id == snippetID }) {
                $0.snippets[idx].recordUse()
            }
        }
        return .success(())
    }
}

private final class InMemorySnippetStore: SnippetStore, Sendable {
    let url = URL(fileURLWithPath: "/tmp/in-memory-snippets.json")
    private let storage = OSAllocatedUnfairLock<[StoredSnippet]>(initialState: [])
    var snippets: [StoredSnippet] {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
    func load() -> [StoredSnippet] { snippets }
    @discardableResult func save(_ snippets: [StoredSnippet]) -> Result<Void, Error> { self.snippets = snippets; return .success(()) }
}
