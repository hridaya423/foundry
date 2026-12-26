import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

final class CommandRankingTests: XCTestCase {
    func testSlowProviderDoesNotBlockFastProvider() async {
        let registry = CommandRegistry(
            providers: [
                SlowProvider(),
                TestProvider(results: [command(id: "test.fast", title: "Fast Result")])
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )
        let startedAt = Date()

        let results = await registry.fullResults(matching: "result")

        XCTAssertEqual(results.first?.id, "test.fast")
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2, "must return on the 250 ms provider timeout, not wait for the 5 s provider")
    }

    func testProviderErrorDoesNotPoisonOtherResults() async {
        let registry = CommandRegistry(
            providers: [
                FailingProvider(),
                TestProvider(results: [command(id: "test.healthy", title: "Healthy Result")])
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "result")

        XCTAssertTrue(results.contains { $0.id == "test.healthy" })
    }

    func testCancellationInsensitiveProviderCannotRunOverlappingSearches() async throws {
        let probe = OverlapProbe()
        let registry = CommandRegistry(
            providers: [CancellationInsensitiveProvider(probe: probe)],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        _ = await registry.immediateResults(matching: "first")
        _ = await registry.immediateResults(matching: "second")
        try await Task.sleep(for: .milliseconds(180))
        let maximumConcurrent = await probe.maximumConcurrent()

        XCTAssertEqual(maximumConcurrent, 1)
    }

    func testTimedOutProviderIsCancelledSoLaterSearchesCanRecover() async throws {
        let probe = InvocationProbe()
        let registry = CommandRegistry(
            providers: [RecoveringSlowProvider(probe: probe)],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        _ = await registry.immediateResults(matching: "first")
        try await Task.sleep(for: .milliseconds(20))
        _ = await registry.immediateResults(matching: "second")

        let count = await probe.count()
        XCTAssertEqual(count, 2)
    }

    func testCancellationInsensitiveProviderDoesNotBlockNewSearch() async throws {
        let probe = NonCooperativeSearchProbe()
        let completion = CompletionProbe()
        let registry = CommandRegistry(
            providers: [NonCooperativeProvider(probe: probe)],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let first = Task { await registry.immediateResults(matching: "first") }
        await probe.waitUntilEntered()
        _ = await first.value

        let secondCompleted = expectation(description: "second search completes while the first provider is blocked")
        let second = Task {
            _ = await registry.immediateResults(matching: "second")
            await completion.mark()
            secondCompleted.fulfill()
        }
        await fulfillment(of: [secondCompleted], timeout: 1)
        let completedBeforeRelease = await completion.value()

        await probe.release()
        await second.value

        XCTAssertTrue(completedBeforeRelease)
    }

    func testCancelledQueuedSearchDoesNotStartProviderWork() async throws {
        let probe = NonCooperativeSearchProbe()
        let scheduler = CommandProviderScheduler(diagnostics: DiagnosticsService())
        let provider = NonCooperativeProvider(probe: probe)

        let first = Task {
            await scheduler.search(
                query: "first",
                providers: [provider],
                aliases: [:],
                sensitivity: .medium,
                timeout: .seconds(1)
            )
        }
        await probe.waitUntilEntered()

        let second = Task {
            await scheduler.search(
                query: "second",
                providers: [provider],
                aliases: [:],
                sensitivity: .medium,
                timeout: .seconds(1)
            )
        }
        try await Task.sleep(for: .milliseconds(10))
        second.cancel()
        await probe.release()

        _ = await first.value
        _ = await second.value

        let callCount = await probe.callCount()
        XCTAssertEqual(callCount, 1)
    }

    func testFallbackEligibilityCanSuppressAProviderFallbackResult() async throws {
        let configURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: configURL) }
        let config = ConfigService(diagnostics: DiagnosticsService(), url: configURL)
        var preference = CommandPreference()
        preference.fallbackEligible = false
        try config.updateCommandPreference(preference, for: "test.fallback")

        let registry = CommandRegistry(
            providers: [FallbackProvider()],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService(),
            configService: config
        )

        let results = await registry.fullResults(matching: "fallback")

        XCTAssertFalse(results.contains { $0.id == "test.fallback" })
    }

    func testConfiguredAliasesParticipateInRuntimeRanking() async throws {
        let configURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: configURL) }
        let config = ConfigService(diagnostics: DiagnosticsService(), url: configURL)
        var preference = CommandPreference()
        preference.aliases = ["ship"]
        try config.updateCommandPreference(preference, for: "foundry.settings")

        let registry = CommandRegistry(
            providers: [BuiltInCommandProvider()],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService(),
            configService: config
        )

        let results = await registry.fullResults(matching: "ship")
        XCTAssertEqual(results.first?.id, "foundry.settings")
    }

    func testRelevantLexicalMatchBeatsUnmatchedProviderResults() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.relevant", title: "Open Project"),
                command(id: "test.noisy", title: "Unrelated Result")
            ])],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "project")
        XCTAssertEqual(results.first?.id, "test.relevant")
    }

    func testTitlePrefixesCompeteWithBuiltInAliasesAndRespectConfiguredAliases() async throws {
        let configURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: configURL) }
        let diagnostics = DiagnosticsService()
        let config = ConfigService(diagnostics: diagnostics, url: configURL)
        let registry = CommandRegistry(
            providers: [
                SystemCommandProvider(),
                BuiltInCommandProvider(),
                TestProvider(results: [command(id: "app.calendar", title: "Calendar"), command(id: "app.calc", title: "Calculator")])
            ],
            usageRanking: .scratch(diagnostics), diagnostics: diagnostics, configService: config
        )
        let results = await registry.fullResults(matching: "cal")
        XCTAssertEqual(results.prefix(2).map(\.title), ["Calendar", "Calculator"])
        let restart = await registry.fullResults(matching: "restart f")
        XCTAssertEqual(restart.first?.title, "Restart Finder")
        let file = await registry.fullResults(matching: "file")
        XCTAssertEqual(file.first?.title, "File Shelf")

        var preference = CommandPreference()
        preference.aliases = ["calendar preferences"]
        try config.updateCommandPreference(preference, for: "system.settings")
        let customized = await registry.fullResults(matching: "cal")
        XCTAssertEqual(customized.first?.id, "system.settings")
    }

    func testTyposPreferTheLeadingTitleWordOverIncidentalMentions() async {
        let registry = CommandRegistry(
            providers: [SystemCommandProvider(), BuiltInCommandProvider(), TestProvider(results: [command(id: "app.calendar", title: "Calendar")])],
            usageRanking: .scratch(DiagnosticsService()), diagnostics: DiagnosticsService()
        )
        for query in ["calender", "calndar"] {
            let results = await registry.fullResults(matching: query)
            XCTAssertEqual(results.first?.title, "Calendar", query)
        }
        for query in ["clipbaord", "clipboad", "clipbord"] {
            let results = await registry.fullResults(matching: query)
            XCTAssertEqual(results.first?.title, "Clipboard History", query)
        }
    }

    func testExactTitleAndWholeWordPrefixBeatShorterPartialMatches() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.set", title: "Set", aliases: ["settings"]),
                command(id: "test.setup", title: "Setup Tool", aliases: ["setup"]),
                command(id: "test.note", title: "Note Taking Assistant"),
                command(id: "test.notes", title: "Notes")
            ])],
            usageRanking: .scratch(DiagnosticsService()), diagnostics: DiagnosticsService()
        )
        let exact = await registry.fullResults(matching: "set")
        XCTAssertEqual(exact.first?.id, "test.set")
        let prefix = await registry.fullResults(matching: "note")
        XCTAssertEqual(prefix.first?.id, "test.note")
    }

    func testExplicitRouteBeatsLexicalCandidates() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.calculation", title: "4", route: .calculator),
                command(id: "test.static", title: "Calculator")
            ])],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "2 + 2")
        XCTAssertEqual(results.first?.id, "test.calculation")
    }

    func testUnmatchedResultsUseStableLexicalOrdering() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.history", title: "History Result", route: .browserHistory),
                command(id: "test.tab", title: "Tab Result", route: .browserTab)
            ])],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "unrelated")
        XCTAssertEqual(results.first?.id, "test.history")
    }

    func testExactAliasBeatsUnrelatedRoutedResults() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.download", title: "youtube.com video", route: .mediaDownload),
                command(id: "test.emoji", title: "Emoji & Symbols", aliases: ["characters"])
            ])],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "characters")
        XCTAssertEqual(results.first?.id, "test.emoji")
    }

    func testMediaURLSearchSuppressesUnrelatedResults() async {
        let registry = CommandRegistry(
            providers: [
                UnrelatedSearchProvider(),
                MediaDownloadProvider()
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )
        let query = "https://www.youtube.com/watch?v=video"

        let immediateResults = await registry.immediateResults(matching: query)
        let completeResults = await registry.fullResults(matching: query)

        XCTAssertTrue(immediateResults.isEmpty)
        XCTAssertEqual(completeResults.map(\.route), [.mediaDownload])
    }

    func testFileQuerySkipsUnrelatedProvidersInBothPhases() async {
        let diagnostics = DiagnosticsService()
        let files = FileSearchProvider(scope: URL(fileURLWithPath: "/Users/test")) { _, _ in
            ["/Users/test/report.pdf"]
        }
        let registry = CommandRegistry(
            providers: [UnrelatedSearchProvider(), files, MediaDownloadProvider()],
            usageRanking: UsageRankingStore.scratch(diagnostics),
            diagnostics: diagnostics
        )

        let results = await registry.fullResults(matching: "F report")
        XCTAssertEqual(results.map(\.title), ["report.pdf"])
    }

    func testExactTitleBeatsProviderKeyword() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.keyword", title: "Character Tools", searchKeywords: ["characters"]),
                command(id: "test.title", title: "Characters")
            ])],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "characters")
        XCTAssertEqual(results.first?.id, "test.title")
    }

    func testUsageNeverPromotesWeakMatchesAboveStrongerLexicalTiers() async throws {
        let configURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: configURL) }
        let config = ConfigService(diagnostics: DiagnosticsService(), url: configURL)
        try config.updateSearchSensitivity(.low)
        let usageURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: usageURL) }
        let usageRanking = UsageRankingStore(diagnostics: DiagnosticsService(), url: usageURL)

        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.prefix", title: "Wi-Fi Settings"),
                command(id: "test.fuzzy", title: "Wild Fire Selector")
            ])],
            usageRanking: usageRanking,
            diagnostics: DiagnosticsService(),
            configService: config
        )

        usageRanking.recordExecution(resultID: "test.fuzzy", query: "wifi")

        let results = await registry.fullResults(matching: "wifi")
        XCTAssertEqual(results.first?.id, "test.prefix")
    }

    func testUsageCanReorderComparableTitleMatches() async {
        let usageURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: usageURL) }
        let usageRanking = UsageRankingStore(diagnostics: DiagnosticsService(), url: usageURL)
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.calendar", title: "Calendar"),
                command(id: "test.calculator", title: "Calculator")
            ])],
            usageRanking: usageRanking,
            diagnostics: DiagnosticsService()
        )

        usageRanking.recordExecution(resultID: "test.calculator", query: "cal")
        let results = await registry.fullResults(matching: "cal")
        XCTAssertEqual(results.first?.id, "test.calculator")
    }

    /// The audit's golden case: typing "als" surfaced Tailscale (a mid-word
    /// fuzzy) above "Almost Maximize Window" (a word-boundary fuzzy — 'a'
    /// starts a word). With one flat scalar order the boundary-aware match
    /// wins; bucketing can no longer lift a weaker provider's result past it.
    func testWordBoundaryFuzzyBeatsMidWordAppFuzzy() async {
        let registry = CommandRegistry(
            providers: [
                TestProvider(results: [command(id: "app.com.tailscale", title: "Tailscale")], id: "test.apps"),
                TestProvider(results: [command(id: "command.window.almost-maximize", title: "Almost Maximize Window")], id: "test.commands"),
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "als")

        XCTAssertEqual(results.first?.id, "command.window.almost-maximize")
    }

    /// A weak app match must not outrank a strong command match — the old
    /// section bucketing put every app ahead of every command.
    func testStrongCommandMatchBeatsWeakAppMatch() async {
        let registry = CommandRegistry(
            providers: [
                TestProvider(results: [command(id: "app.com.fanimax", title: "Fanimax Pro")], id: "test.apps"),
                TestProvider(results: [command(id: "command.window.maximize", title: "Maximize Window")], id: "test.commands"),
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "max")

        XCTAssertEqual(results.first?.id, "command.window.maximize")
    }

    /// Provider return order must not leak into the final order — the score
    /// plus deterministic tie-breaks is a total order.
    func testOrderingIsDeterministicAcrossProviderOrder() async {
        let app = command(id: "app.example.bravo", title: "Bravo")
        let cmd = command(id: "command.alpha", title: "Alpha Command")
        let ordered = CommandRegistry(
            providers: [
                TestProvider(results: [app], id: "test.a"),
                TestProvider(results: [cmd], id: "test.b"),
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )
        let reversed = CommandRegistry(
            providers: [
                TestProvider(results: [cmd], id: "test.b"),
                TestProvider(results: [app], id: "test.a"),
            ],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )
        let query = "zzz no lexical match"

        let first = await ordered.fullResults(matching: query).map(\.id)
        let second = await reversed.fullResults(matching: query).map(\.id)

        XCTAssertEqual(first, second)
    }

    /// A heavily-used result may pass an equally-tiered match, but frecency
    /// must not vault it over a clearly stronger lexical match.
    func testHeavyUsageStillCannotCrossTierBoundaries() async {
        let usageURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: usageURL) }
        let usageRanking = UsageRankingStore(diagnostics: DiagnosticsService(), url: usageURL)
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.exact", title: "Terminal"),
                command(id: "test.keyword", title: "Unrelated Helper", searchKeywords: ["terminal"]),
            ])],
            usageRanking: usageRanking,
            diagnostics: DiagnosticsService()
        )

        for _ in 0..<50 {
            usageRanking.recordExecution(resultID: "test.keyword", query: "terminal")
        }
        let results = await registry.fullResults(matching: "terminal")

        XCTAssertEqual(results.first?.id, "test.exact")
    }

    func testEquivalentResultsUseStableIDTieBreakers() async {
        let registry = CommandRegistry(
            providers: [TestProvider(results: [
                command(id: "test.z", title: "Thing"),
                command(id: "test.a", title: "Thing")
            ])],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )

        let results = await registry.fullResults(matching: "thing")
        XCTAssertEqual(results.map(\.id), ["test.a", "test.z"])
    }

    func testUsageBoostFollowsTheQueryInsteadOfApplyingGlobally() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UsageRankingStore(diagnostics: DiagnosticsService(), url: url)
        let result = command(id: "test.command", title: "Test Command")

        store.recordExecution(resultID: result.id, query: "alpha")

        let alphaBoost = store.usageBoost(for: result.id, query: "alpha")
        let betaBoost = store.usageBoost(for: result.id, query: "beta")
        XCTAssertGreaterThan(alphaBoost, betaBoost)
    }

    func testUsageLearnsFromLongerQueriesForShorterPrefixes() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UsageRankingStore(diagnostics: DiagnosticsService(), url: url)
        let result = command(id: "test.calendar", title: "Calendar")

        store.recordExecution(resultID: result.id, query: "calendar")

        XCTAssertGreaterThan(
            store.usageBoost(for: result.id, query: "cal"),
            store.usageBoost(for: result.id, query: "other")
        )
    }

    func testResetRankingRemovesGlobalAndQueryHistory() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UsageRankingStore(diagnostics: DiagnosticsService(), url: url)
        let result = command(id: "test.command", title: "Test Command")

        store.recordExecution(resultID: result.id, query: "alpha")
        store.resetRanking(for: result.id)

        XCTAssertEqual(store.usageBoost(for: result.id, query: "alpha"), 0)
    }

    func testUsageStoreFlushPersistsDebouncedExecutionsAndBatchLookupMatchesSingleLookup() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let diagnostics = DiagnosticsService()
        let store = UsageRankingStore(diagnostics: diagnostics, url: url, persistDebounce: 10)

        store.recordExecution(resultID: "cmd.alpha", query: "calendar")
        store.recordExecution(resultID: "cmd.beta", query: "calculator")
        store.flush()

        let reloaded = UsageRankingStore(diagnostics: diagnostics, url: url)
        XCTAssertTrue(reloaded.hasUsage(for: "cmd.alpha"))
        XCTAssertTrue(reloaded.hasUsage(for: "cmd.beta"))

        let ids = ["cmd.alpha", "cmd.beta", "cmd.unused"]
        let batch = reloaded.usageBoosts(for: ids, query: "cal")
        for id in ids {
            let expected = reloaded.usageBoost(for: id, query: "cal")
            XCTAssertEqual(batch[id] ?? 0, expected, accuracy: 0.0001, id)
        }
    }

    private func command(id: String, title: String, aliases: [String] = [], searchKeywords: [String] = [], route: SearchRoute? = nil) -> CommandResult {
        CommandResult(
            id: id,
            title: title,
            subtitle: nil,
            icon: CommandIcon(fallback: "T"),
            searchAliases: aliases,
            searchKeywords: searchKeywords,
            route: route,
            payload: .command,
            primaryAction: CommandAction(id: id + ".open", title: "Open", behavior: OpenHomeAction()),
            secondaryActions: []
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("foundry-ranking-\(UUID().uuidString).json")
    }

    private struct TestProvider: CommandProvider {
        let id: String
        let resultsToReturn: [CommandResult]

        init(results: [CommandResult], id: String = "test.provider") {
            self.id = id
            resultsToReturn = results
        }

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            resultsToReturn
        }
    }

    private struct UnrelatedSearchProvider: CommandProvider {
        let id = "test.unrelated"
        var searchPolicy: CommandProviderSearchPolicy {
            CommandProviderSearchPolicy(tier: .immediate, includesSupplementalResults: true)
        }

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            XCTFail("Scoped queries should skip unrelated searches")
            return []
        }

        func supplementalResults(matching query: String, sensitivity: SearchSensitivity) -> [CommandResult] {
            XCTFail("Scoped queries should skip unrelated suggestions")
            return []
        }
    }

    private struct SlowProvider: CommandProvider {
        let id = "test.slow"

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            try? await Task.sleep(for: .seconds(5))
            return []
        }
    }

    private struct FailingProvider: CommandProvider {
        let id = "test.failing"

        func search(_ request: CommandSearchRequest) async throws -> [CommandResult] {
            throw Failure.unavailable
        }

        private enum Failure: LocalizedError {
            case unavailable

            var errorDescription: String? { "Unavailable" }
        }
    }

    private struct CancellationInsensitiveProvider: CommandProvider {
        let id = "test.cancellation-insensitive"
        let probe: OverlapProbe

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            await probe.enter()
            try? await Task.sleep(for: .milliseconds(150))
            await probe.leave()
            return []
        }
    }

    private struct RecoveringSlowProvider: CommandProvider {
        let id = "test.recovering-slow"
        let probe: InvocationProbe

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            await probe.record()
            try? await Task.sleep(for: .seconds(5))
            return []
        }
    }

    private struct NonCooperativeProvider: CommandProvider {
        let id = "test.non-cooperative"
        let probe: NonCooperativeSearchProbe

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            await probe.enter()
            await probe.waitForRelease()
            return []
        }
    }

    private struct FallbackProvider: CommandProvider {
        let id = "test.fallback-provider"

        func search(_ request: CommandSearchRequest) async -> [CommandResult] { [] }

        func fallbackResults(matching query: String, sensitivity: SearchSensitivity) async throws -> [CommandResult] {
            [CommandResult(
                id: "test.fallback",
                title: "Fallback result",
                subtitle: nil,
                icon: CommandIcon(fallback: "F"),
                payload: .command,
                primaryAction: CommandAction(id: "test.fallback.open", title: "Open", behavior: OpenHomeAction()),
                secondaryActions: []
            )]
        }
    }

    private actor OverlapProbe {
        private var active = 0
        private var maximum = 0

        func enter() {
            active += 1
            maximum = max(maximum, active)
        }

        func leave() {
            active -= 1
        }

        func maximumConcurrent() -> Int {
            maximum
        }
    }

    private actor InvocationProbe {
        private var value = 0
        func record() { value += 1 }
        func count() -> Int { value }
    }

    private actor NonCooperativeSearchProbe {
        private var calls = 0
        private var released = false
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var enteredContinuation: CheckedContinuation<Void, Never>?

        func enter() {
            calls += 1
            enteredContinuation?.resume()
            enteredContinuation = nil
        }

        func waitUntilEntered() async {
            if calls > 0 { return }
            await withCheckedContinuation { continuation in
                enteredContinuation = continuation
            }
        }

        func callCount() -> Int { calls }

        func waitForRelease() async {
            if released { return }
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func release() {
            released = true
            let pending = continuations
            continuations.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    private actor CompletionProbe {
        private var completed = false

        func mark() { completed = true }
        func value() -> Bool { completed }
    }
}
