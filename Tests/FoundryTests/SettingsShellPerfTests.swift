import Foundation
import Observation
import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

final class SettingsShellPerfTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        AppDisplayNameCache.clearForTesting()
        ScriptsSettingsPane.clearCountCacheForTesting()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "perf15") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - FoundryBackup

    func testFoundryBackupDecodePopulatesDecodedConfigAndMatchesSensitiveChanges() throws {
        let src = try makeTempDir("bak-src")
        let dst = try makeTempDir("bak-dst")
        let source = FoundryBackup.Locations(
            config: src.appendingPathComponent("config.json"),
            snippets: src.appendingPathComponent("snippets.json"),
            quicklinks: src.appendingPathComponent("quicklinks.json"),
            usage: src.appendingPathComponent("usage.json")
        )
        let dest = FoundryBackup.Locations(
            config: dst.appendingPathComponent("config.json"),
            snippets: dst.appendingPathComponent("snippets.json"),
            quicklinks: dst.appendingPathComponent("quicklinks.json"),
            usage: dst.appendingPathComponent("usage.json")
        )

        var cfg = FoundryConfig(hotkey: .optionSpace)
        cfg.commandPreferences["system.lock"] = CommandPreference(
            globalHotkey: CommandHotkey(keyCode: 37, modifiers: 256, displayName: "⌘L")
        )
        cfg.localState.trustedScriptDirectories = ["/tmp/backup-untrusted"]
        var profile = AIProviderProfile.ollamaDefault
        profile.endpoint = "https://custom-ai.example.com/v1"
        cfg.ai.profiles = [profile]

        try JSONEncoder().encode(cfg).write(to: source.config)
        try JSONEncoder().encode([StoredSnippet(title: "S1", content: "Hello")]).write(to: source.snippets)
        try JSONEncoder().encode(QuicklinkTemplate.defaults).write(to: source.quicklinks)
        try Data(#"{"cmd.a":{"count":3,"lastUsed":1700000000}}"#.utf8).write(to: source.usage)

        let raw = try FoundryBackup.make(
            locations: source,
            scriptDirectories: ["/tmp/scripts-new"],
            appVersion: "1.5.0",
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertNil(raw.decodedConfig)

        var decoded = try FoundryBackup.decode(raw.encoded())
        let expectedConfig = try FoundryConfigMigration.migrate(try JSONEncoder().encode(cfg))
        XCTAssertEqual(decoded.decodedConfig, expectedConfig)
        XCTAssertEqual(decoded, raw)

        // Parity between cached decodedConfig path and uncached make() path.
        let baseline = FoundryConfig()
        XCTAssertEqual(
            decoded.sensitiveChanges(from: baseline, scriptDirectories: ["/tmp/existing"]),
            raw.sensitiveChanges(from: baseline, scriptDirectories: ["/tmp/existing"])
        )

        // Restoring with explicit currentTrustedScriptDirectories preserves local trust without disk decode.
        let scripts = ScriptDirectoryStore(localState: LocalStateStore())
        try decoded.restore(
            to: dest,
            scripts: scripts,
            currentTrustedScriptDirectories: ["/tmp/local-trusted"]
        )
        let restored = try JSONDecoder().decode(FoundryConfig.self, from: Data(contentsOf: dest.config))
        XCTAssertEqual(restored.localState.trustedScriptDirectories, ["/tmp/local-trusted"])
        XCTAssertEqual(restored.hotkey, .optionSpace)
        XCTAssertEqual(scripts.directories, ["/tmp/scripts-new"])

        // Restoring when backup trust already equals local trust preserves config identically via direct write fast path.
        let dstFast = try makeTempDir("bak-fast")
        let destFast = FoundryBackup.Locations(
            config: dstFast.appendingPathComponent("config.json"),
            snippets: dstFast.appendingPathComponent("snippets.json"),
            quicklinks: dstFast.appendingPathComponent("quicklinks.json"),
            usage: dstFast.appendingPathComponent("usage.json")
        )
        try decoded.restore(
            to: destFast,
            scripts: ScriptDirectoryStore(localState: LocalStateStore()),
            currentTrustedScriptDirectories: ["/tmp/backup-untrusted"]
        )
        XCTAssertEqual(try Data(contentsOf: destFast.config), decoded.files["config.json"])

        // Mutating files invalidates cached decodedConfig.
        decoded.files["usage.json"] = Data("{}".utf8)
        XCTAssertNil(decoded.decodedConfig)
    }

    func testFoundryBackupDecodeRejectsNonObjectAndCorruptUsageJSON() throws {
        let src = try makeTempDir("bak-usage")
        let source = FoundryBackup.Locations(
            config: src.appendingPathComponent("config.json"),
            snippets: src.appendingPathComponent("snippets.json"),
            quicklinks: src.appendingPathComponent("quicklinks.json"),
            usage: src.appendingPathComponent("usage.json")
        )
        try JSONEncoder().encode(FoundryConfig()).write(to: source.config)
        try Data("[1,2,3]".utf8).write(to: source.usage)
        let arrayUsage = try FoundryBackup.make(locations: source, scriptDirectories: [], appVersion: "1.5.0")
        XCTAssertThrowsError(try FoundryBackup.decode(arrayUsage.encoded())) {
            XCTAssertEqual($0 as? FoundryBackup.BackupError, .damaged("usage.json"))
        }

        try Data("{broken".utf8).write(to: source.usage)
        let corruptUsage = try FoundryBackup.make(locations: source, scriptDirectories: [], appVersion: "1.5.0")
        XCTAssertThrowsError(try FoundryBackup.decode(corruptUsage.encoded())) {
            XCTAssertEqual($0 as? FoundryBackup.BackupError, .damaged("usage.json"))
        }
    }

    func testFoundryBackupStressRoundTrip() throws {
        let src = try makeTempDir("bak-stress-src")
        let dst = try makeTempDir("bak-stress-dst")
        let source = FoundryBackup.Locations(
            config: src.appendingPathComponent("config.json"),
            snippets: src.appendingPathComponent("snippets.json"),
            quicklinks: src.appendingPathComponent("quicklinks.json"),
            usage: src.appendingPathComponent("usage.json")
        )
        let dest = FoundryBackup.Locations(
            config: dst.appendingPathComponent("config.json"),
            snippets: dst.appendingPathComponent("snippets.json"),
            quicklinks: dst.appendingPathComponent("quicklinks.json"),
            usage: dst.appendingPathComponent("usage.json")
        )
        var cfg = FoundryConfig()
        for i in 0..<500 {
            cfg.commandPreferences["cmd.\(i)"] = CommandPreference(isEnabled: i % 2 == 0, aliases: ["a\(i)"])
        }
        try JSONEncoder().encode(cfg).write(to: source.config)
        let snippets = (0..<200).map { StoredSnippet(title: "S\($0)", content: "Body \($0)", keyword: "k\($0)") }
        try JSONEncoder().encode(snippets).write(to: source.snippets)
        let links = (0..<100).map { Quicklink(name: "Q\($0)", link: "https://example.com/\($0)", keyword: "q\($0)") }
        try JSONEncoder().encode(links).write(to: source.quicklinks)
        var usage: [String: [String: Int]] = [:]
        for i in 0..<1_000 { usage["cmd.\(i)"] = ["count": i + 1] }
        try JSONEncoder().encode(usage).write(to: source.usage)

        let encoded = try FoundryBackup.make(locations: source, scriptDirectories: ["/tmp/s"], appVersion: "1.5.0").encoded()
        let decoded = try FoundryBackup.decode(encoded)
        XCTAssertEqual(decoded.decodedConfig?.commandPreferences.count, 500)
        try decoded.restore(to: dest, scripts: ScriptDirectoryStore(localState: LocalStateStore()), currentTrustedScriptDirectories: [])
        XCTAssertEqual(try Data(contentsOf: dest.config), decoded.files["config.json"])
    }

    // MARK: - LocalStateStore.get projection

    func testLocalStateStoreGetProjectsFieldsForStandaloneAndBoundStores() throws {
        let standalone = LocalStateStore()
        standalone.update {
            $0.firstRunHintShown = true
            $0.launchCount = 42
            $0.mainBrowser = "safari"
            $0.emojiRecents = ["🔥", "🚀"]
            $0.calculatorHistory = [["2+2", "4"]]
        }
        XCTAssertTrue(standalone.get(\.firstRunHintShown))
        XCTAssertEqual(standalone.get(\.launchCount), 42)
        XCTAssertEqual(standalone.get(\.mainBrowser), "safari")
        XCTAssertEqual(standalone.get(\.emojiRecents), ["🔥", "🚀"])
        XCTAssertEqual(standalone.get(\.calculatorHistory), [["2+2", "4"]])

        let dir = try makeTempDir("localstate-bound")
        let service = ConfigService(
            diagnostics: DiagnosticsService(),
            url: dir.appendingPathComponent("config.json"),
            persistDebounce: 60,
            legacyDefaults: nil
        )
        let bound = LocalStateStore(service: service)
        try service.updateLocalState {
            $0.firstRunHintShown = true
            $0.mainBrowser = "firefox"
            $0.trustedScriptDirectories = ["/tmp/ok"]
        }
        XCTAssertTrue(bound.get(\.firstRunHintShown))
        XCTAssertEqual(bound.get(\.mainBrowser), "firefox")
        XCTAssertEqual(bound.get(\.trustedScriptDirectories), ["/tmp/ok"])
        service.discardPending()
    }

    // MARK: - SettingsSearch parity

    func testSettingsSearchMatchesReferenceLocalizedImplementation() {
        func referenceMatches(_ query: String) -> [SettingItem] {
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard needle.isEmpty == false else { return [] }
            return SettingsSearch.items.filter { item in
                ([item.title, item.pane.title] + item.keywords).contains { $0.localizedCaseInsensitiveContains(needle) }
            }
        }

        let queries = [
            "", "   ", "hotkey", "HOTKEY", "Launch at LOGIN", "clip", "ollama",
            "compact", "export", "weather", "raycast", "zzzz-missing",
            "shortcut", "general", "permissions", "file search", "a", " ",
            "café", "日本語", "hotkey\0keyboard", "Global shortcutGeneral"
        ]
        for query in queries {
            XCTAssertEqual(
                SettingsSearch.matches(query),
                referenceMatches(query),
                "mismatch for query \(query.debugDescription)"
            )
        }
        for item in SettingsSearch.items {
            XCTAssertEqual(SettingsSearch.matches(item.title), referenceMatches(item.title))
            for keyword in item.keywords {
                XCTAssertEqual(SettingsSearch.matches(keyword), referenceMatches(keyword))
            }
        }
    }

    // MARK: - PermissionHealthState async & no-redundant-write

    @MainActor
    func testPermissionHealthAsyncRefreshRunsOffMainAndSkipsRedundantWrites() async {
        final class ProbeBox: @unchecked Sendable {
            private let lock = NSLock()
            var trusted = false
            var screen = false
            var ranOnMain: [Bool] = []
            var callCount = 0

            func readTrusted() -> Bool {
                lock.withLock {
                    callCount += 1
                    ranOnMain.append(Thread.isMainThread)
                    return trusted
                }
            }

            func readScreen() -> Bool {
                lock.withLock {
                    ranOnMain.append(Thread.isMainThread)
                    return screen
                }
            }

            func set(trusted: Bool, screen: Bool) {
                lock.withLock {
                    self.trusted = trusted
                    self.screen = screen
                }
            }
        }

        let box = ProbeBox()
        let health = PermissionHealthState(
            asyncAccessibilityTrusted: { box.readTrusted() },
            asyncScreenCaptureAllowed: { box.readScreen() },
            localState: LocalStateStore(),
            prompt: {},
            open: { _ in },
            requestScreenCapture: {}
        )

        XCTAssertEqual(health.status(for: .accessibility), .notGranted)
        XCTAssertEqual(health.status(for: .screenRecording), .notGranted)
        XCTAssertEqual(health.status(for: .automation), .askedOnUse)

        final class WriteCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() { lock.withLock { count += 1 } }
        }

        // First refresh with unchanged values (false, false) must NOT trigger an observation write.
        let writes = WriteCounter()
        withObservationTracking {
            _ = health.statuses
        } onChange: {
            writes.increment()
        }
        health.refresh()
        await health.waitForPendingRefreshForTesting()
        XCTAssertEqual(writes.count, 0)
        XCTAssertTrue(box.ranOnMain.allSatisfy { $0 == false }, "probes must run off main thread")

        // Second refresh with changed values MUST trigger an observation write and update statuses.
        box.set(trusted: true, screen: true)
        let changedWrites = WriteCounter()
        withObservationTracking {
            _ = health.statuses
        } onChange: {
            changedWrites.increment()
        }
        health.refresh()
        await health.waitForPendingRefreshForTesting()
        XCTAssertEqual(changedWrites.count, 1)
        XCTAssertEqual(health.status(for: .accessibility), .granted)
        XCTAssertEqual(health.status(for: .screenRecording), .granted)

        // Third refresh with same granted values must NOT trigger another write.
        let thirdWrites = WriteCounter()
        withObservationTracking {
            _ = health.statuses
        } onChange: {
            thirdWrites.increment()
        }
        health.refresh()
        await health.waitForPendingRefreshForTesting()
        XCTAssertEqual(thirdWrites.count, 0)
    }

    @MainActor
    func testPermissionHealthAsyncRefreshGuardsOverlappingCalls() async {
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func increment() { lock.withLock { value += 1 } }
        }
        let calls = Counter()
        let health = PermissionHealthState(
            asyncAccessibilityTrusted: {
                calls.increment()
                entered.continuation.yield()
                release.wait()
                return true
            },
            asyncScreenCaptureAllowed: { false },
            localState: LocalStateStore(),
            prompt: {},
            open: { _ in },
            requestScreenCapture: {}
        )

        health.refresh()
        for await _ in entered.stream { break }
        // Overlapping refreshes while the first detached probe is in flight must be ignored.
        for _ in 0..<5 { health.refresh() }
        release.signal()
        await health.waitForPendingRefreshForTesting()

        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(health.status(for: .accessibility), .granted)
    }

    @MainActor
    func testPermissionHealthDefaultInitStartsWithSafeDefaultsWithoutBlocking() {
        let health = PermissionHealthState()
        XCTAssertEqual(health.status(for: .automation), .askedOnUse)
        XCTAssertEqual(health.status(for: .accessibility), .notGranted)
        XCTAssertEqual(health.status(for: .screenRecording), .notGranted)
        health.stopPolling()
    }

    // MARK: - HomeAccessoryStrip newestClipboardItem

    func testHomeAccessoryStripNewestClipboardItemCases() {
        func makeItem(_ id: String, seconds: TimeInterval, pinned: Bool = false) -> ClipboardHistoryItem {
            ClipboardHistoryItem(
                id: id,
                payload: .text(id),
                createdAt: Date(timeIntervalSince1970: seconds),
                isPinned: pinned
            )
        }

        XCTAssertNil(HomeAccessoryStrip.newestClipboardItem(in: []))
        let single = makeItem("only", seconds: 100)
        XCTAssertEqual(HomeAccessoryStrip.newestClipboardItem(in: [single])?.id, "only")

        // 10,000 items newest-first (standard ClipboardHistoryState ordering).
        let tenK = (0..<10_000).map { i in
            makeItem("item-\(i)", seconds: TimeInterval(100_000 - i))
        }
        XCTAssertEqual(HomeAccessoryStrip.newestClipboardItem(in: tenK)?.id, "item-0")

        // Pinned prefix older than first unpinned.
        let pinnedOlder = [
            makeItem("pin-1", seconds: 50, pinned: true),
            makeItem("pin-2", seconds: 80, pinned: true),
            makeItem("newest-unpinned", seconds: 500, pinned: false),
            makeItem("older-unpinned", seconds: 200, pinned: false)
        ]
        XCTAssertEqual(HomeAccessoryStrip.newestClipboardItem(in: pinnedOlder)?.id, "newest-unpinned")

        // Pinned prefix contains the newest item overall.
        let pinnedNewer = [
            makeItem("pin-1", seconds: 50, pinned: true),
            makeItem("pin-newest", seconds: 900, pinned: true),
            makeItem("unpinned-1", seconds: 500, pinned: false),
            makeItem("unpinned-2", seconds: 200, pinned: false)
        ]
        XCTAssertEqual(HomeAccessoryStrip.newestClipboardItem(in: pinnedNewer)?.id, "pin-newest")

        // All pinned items.
        let allPinned = [
            makeItem("p1", seconds: 10, pinned: true),
            makeItem("p2", seconds: 300, pinned: true),
            makeItem("p3", seconds: 200, pinned: true)
        ]
        XCTAssertEqual(HomeAccessoryStrip.newestClipboardItem(in: allPinned)?.id, "p2")

        // Arbitrarily ordered (oldest-first) triggers safe fallback.
        let ascending = [
            makeItem("a", seconds: 10),
            makeItem("b", seconds: 20),
            makeItem("c", seconds: 30)
        ]
        XCTAssertEqual(HomeAccessoryStrip.newestClipboardItem(in: ascending)?.id, "c")
    }

    // MARK: - ExcludedApps / AppDisplayNameCache & ScriptsSettingsPane

    @MainActor
    func testAppDisplayNameCacheResolvesAppsAndFolders() throws {
        AppDisplayNameCache.clearForTesting()
        let missingID = "com.foundry.nonexistent.\(UUID().uuidString)"
        XCTAssertEqual(ExcludedAppsRow.appName(for: missingID), missingID)
        XCTAssertEqual(QuicklinksSettingsPane.appName(for: missingID), missingID)
        XCTAssertNil(QuicklinksSettingsPane.appName(for: nil))

        let dir = try makeTempDir("display-names")
        let displayApp = dir.appendingPathComponent("RawName.app")
        try FileManager.default.createDirectory(at: displayApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let displayPlist: [String: Any] = ["CFBundleDisplayName": "Pretty App", "CFBundleName": "InternalName"]
        try PropertyListSerialization.data(fromPropertyList: displayPlist, format: .xml, options: 0)
            .write(to: displayApp.appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(AppDisplayNameCache.folderDisplayName(for: displayApp.path), "Pretty App")

        let plainApp = dir.appendingPathComponent("FallbackApp.app")
        try FileManager.default.createDirectory(at: plainApp, withIntermediateDirectories: true)
        XCTAssertEqual(AppDisplayNameCache.folderDisplayName(for: plainApp.path), "FallbackApp")

        let folder = dir.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(AppDisplayNameCache.folderDisplayName(for: folder.path), "Projects")
        XCTAssertEqual(AppDisplayNameCache.folderDisplayName(for: folder.path + "/"), "Projects")
        XCTAssertEqual(AppDisplayNameCache.folderDisplayName(for: "/"), "/")
    }

    func testScriptsSettingsPaneCachedScriptCountTracksChanges() throws {
        ScriptsSettingsPane.clearCountCacheForTesting()
        let dir = try makeTempDir("scripts-cache")
        func writeScript(_ name: String) throws {
            let url = dir.appendingPathComponent(name)
            try "#!/bin/bash\n# @raycast.schemaVersion 1\n# @raycast.title \(name)\necho ok\n"
                .write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        try writeScript("one.sh")
        try writeScript("two.sh")
        XCTAssertEqual(ScriptsSettingsPane.cachedScriptCount(for: dir.path), 2)
        // Cached hit returns identical count.
        XCTAssertEqual(ScriptsSettingsPane.cachedScriptCount(for: dir.path), 2)

        try writeScript("three.sh")
        XCTAssertEqual(ScriptsSettingsPane.cachedScriptCount(for: dir.path, forceScan: true), 3)
        XCTAssertEqual(ScriptsSettingsPane.cachedScriptCount(for: dir.path), 3)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appendingPathComponent("one.sh").path)
        XCTAssertEqual(ScriptsSettingsPane.cachedScriptCount(for: dir.path), 2)
    }

    // MARK: - AISettingsState cached credential presence

    @MainActor
    func testAISettingsStateCachesCredentialPresenceAndUpdatesOnMutations() async throws {
        final class CountingCredentialStore: AICredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [UUID: AICredential] = [:]
            var readCount = 0

            func seed(_ credential: AICredential, for id: UUID) {
                lock.withLock { storage[id] = credential }
            }

            func credential(for profileID: UUID) throws -> AICredential? {
                lock.withLock {
                    readCount += 1
                    return storage[profileID]
                }
            }

            func save(_ credential: AICredential, for profileID: UUID) throws {
                lock.withLock { storage[profileID] = credential }
            }

            func delete(for profileID: UUID) throws {
                _ = lock.withLock { storage.removeValue(forKey: profileID) }
            }
        }

        let dir = try makeTempDir("ai-cred-cache")
        let config = ConfigService(
            diagnostics: DiagnosticsService(),
            url: dir.appendingPathComponent("config.json"),
            persistDebounce: 60,
            legacyDefaults: nil
        )
        let store = CountingCredentialStore()
        let state = AISettingsState(
            config: config,
            diagnostics: DiagnosticsService(),
            credentialStore: store,
            modelListFetcher: { _ in .loaded([]) }
        )
        defer { state.shutdown(); config.discardPending() }

        state.addAIProfile(presetID: "openai")
        let openAI = try XCTUnwrap(state.selectedAIProfile)
        store.seed(.apiKey("sk-test-12345"), for: openAI.id)

        // Reading cached presence in body path never triggers synchronous Keychain reads.
        XCTAssertEqual(store.readCount, 0)
        XCTAssertFalse(state.aiProfileHasCredential(openAI))
        XCTAssertEqual(store.readCount, 0)

        // Async refresh populates the cache once.
        state.refreshCredentialStatus()
        await waitUntil { state.aiProfileHasCredential(openAI) }
        let readsAfterRefresh = store.readCount
        XCTAssertGreaterThan(readsAfterRefresh, 0)

        // Subsequent body reads hit the cache with zero additional store calls.
        for _ in 0..<20 {
            XCTAssertTrue(state.aiProfileHasCredential(openAI))
        }
        XCTAssertEqual(store.readCount, readsAfterRefresh)

        // Deleting & saving API key updates cache synchronously without re-reading Keychain.
        state.setAIProfileAPIKey("", id: openAI.id)
        XCTAssertFalse(state.aiProfileHasCredential(openAI))
        XCTAssertEqual(store.readCount, readsAfterRefresh)

        state.setAIProfileAPIKey("sk-updated", id: openAI.id)
        XCTAssertTrue(state.aiProfileHasCredential(openAI))
        XCTAssertEqual(store.readCount, readsAfterRefresh)

        // Removing profile clears cache entry.
        state.removeSelectedAIProfile()
        XCTAssertNil(state.hasCredentialByProfileID[openAI.id])
    }

    // MARK: - PanelSession actionListSnapshot

    @MainActor
    func testPanelSessionActionListSnapshotMatchesProperties() throws {
        let dir = try makeTempDir("session-actions")
        let diag = DiagnosticsService()
        let config = ConfigService(diagnostics: diag, url: dir.appendingPathComponent("config.json"), persistDebounce: 60, legacyDefaults: nil)
        let registry = CommandRegistry(providers: [], usageRanking: UsageRankingStore.scratch(diag), diagnostics: diag, configService: config)
        let session = PanelSession(
            registry: registry,
            searchCoordinator: CommandSearchCoordinator(registry: registry, diagnostics: diag),
            configService: config,
            diagnostics: diag
        )
        defer { config.discardPending() }

        let primary = CommandAction(id: "open", title: "Open", behavior: OpenHomeAction())
        let copy = CommandAction(id: "copy", title: "Copy Path", behavior: CopyToClipboardAction("/tmp/a"))
        let delete = CommandAction(id: "delete", title: "Delete", behavior: QuitAction())
        let result = CommandResult(
            id: "r1",
            title: "Item",
            subtitle: nil,
            icon: CommandIcon(fallback: "I"),
            payload: .file(URL(fileURLWithPath: "/tmp/a")),
            primaryAction: primary,
            secondaryActions: [delete, copy]
        )
        session.results = [result]
        session.selectedResultID = result.id

        let snapshot = session.actionListSnapshot()
        XCTAssertEqual(snapshot.selected.map(\.id), ["open", "copy", "delete"])
        XCTAssertEqual(snapshot.visible.map(\.id), session.visibleActions.map(\.id))
        XCTAssertEqual(snapshot.primaryActionID, "open")
        XCTAssertEqual(snapshot.firstDestructiveActionID, "delete")
        XCTAssertEqual(snapshot.shortcuts.keys.sorted(), session.actionShortcuts.keys.sorted())

        // Filter to only destructive action -> no separator needed.
        session.actionFilter = "del"
        let filtered = session.actionListSnapshot()
        XCTAssertEqual(filtered.visible.map(\.id), ["delete"])
        XCTAssertNil(filtered.firstDestructiveActionID)
        XCTAssertEqual(filtered.primaryActionID, "open")
    }

    // MARK: - SettingsStore incremental filtering & single-row updates

    @MainActor
    func testSettingsStoreIncrementalFilteringAndSingleRowUpdatesMatchCatalog() throws {
        let dir = try makeTempDir("settings-store-rows")
        let diag = DiagnosticsService()
        let config = ConfigService(diagnostics: diag, url: dir.appendingPathComponent("config.json"), persistDebounce: 60, legacyDefaults: nil)
        let registry = CommandRegistry(providers: [], usageRanking: UsageRankingStore.scratch(diag), diagnostics: diag, configService: config)
        let store = SettingsStore(configService: config, diagnostics: diag, registry: registry)
        defer { config.discardPending() }

        store.commandDescriptors = (0..<300).map { i in
            CommandDescriptor(
                id: "cmd.\(i)",
                sourceID: i % 2 == 0 ? "foundry.apps" : "foundry.system",
                title: "Command \(String(format: "%03d", i))",
                subtitle: i % 3 == 0 ? "Utilities" : "Tools",
                category: "Apps",
                icon: CommandIcon(fallback: "C", systemName: "app")
            )
        }
        store.rebuildCommandRows()

        func assertMatchesCatalog(_ message: String) {
            let expected = CommandSettingsCatalog.build(
                descriptors: store.commandDescriptors,
                preferences: store.commandPreferences,
                query: store.commandSettingsQuery
            )
            XCTAssertEqual(store.visibleCommandRows, expected.visibleRows, message)
            XCTAssertEqual(store.commandRows.count, expected.rows.count, message)
        }

        assertMatchesCatalog("initial")
        for query in ["c", "co", "com", "command 1", "command 12", "command 1", "util", "", "007", ""] {
            store.commandSettingsQuery = query
            assertMatchesCatalog("query=\(query)")
        }

        store.setCommandFavorite(true, for: "cmd.250")
        assertMatchesCatalog("favorite cmd.250")

        store.setCommandFavorite(true, for: "cmd.10")
        assertMatchesCatalog("favorite cmd.10")

        store.setCommandEnabled(false, for: "cmd.250")
        assertMatchesCatalog("disable cmd.250")

        store.setCommandAliases("rocket, launch", for: "cmd.50")
        store.commandSettingsQuery = "rock"
        assertMatchesCatalog("alias filter")
        XCTAssertEqual(store.visibleCommandRows.map(\.id), ["cmd.50"])

        store.setCommandFavorite(false, for: "cmd.250")
        store.commandSettingsQuery = ""
        assertMatchesCatalog("unfavorite cmd.250")
    }
}
