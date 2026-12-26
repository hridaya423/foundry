import Foundation
import FoundryDomain
import FoundryServices
import os

final class CommandRegistry: Sendable {
    private struct AliasCache {
        var sourcePreferences: [String: CommandPreference] = [:]
        var customAliases: [String: [String]] = [:]
        var aliasKey: String = ""
    }

    private let providers: [CommandProvider]
    private let immediateProviders: [CommandProvider]
    private let supplementalProviders: [CommandProvider]
    private let mediaProvider: MediaDownloadProvider?
    private let fileProvider: FileSearchProvider?
    private let usageRanking: UsageRankingStore
    private let diagnostics: DiagnosticsService
    private let providerScheduler: CommandProviderScheduler
    private let ranker: CommandRanker
    private let configService: ConfigService?
    private let catalogCache: CommandCatalogCache
    private let aliasCache = OSAllocatedUnfairLock(initialState: AliasCache())

    init(providers: [CommandProvider], usageRanking: UsageRankingStore, diagnostics: DiagnosticsService, configService: ConfigService? = nil) {
        self.providers = providers
        self.immediateProviders = providers.filter { $0.searchPolicy.tier == .immediate }
        self.supplementalProviders = providers.filter { $0.searchPolicy.includesSupplementalResults }
        self.mediaProvider = providers.first { $0 is MediaDownloadProvider } as? MediaDownloadProvider
        self.fileProvider = providers.first { $0 is FileSearchProvider } as? FileSearchProvider
        self.usageRanking = usageRanking
        self.diagnostics = diagnostics
        self.providerScheduler = CommandProviderScheduler(diagnostics: diagnostics)
        self.ranker = CommandRanker(usageRanking: usageRanking, configService: configService)
        self.configService = configService
        self.catalogCache = CommandCatalogCache(scheduler: providerScheduler)
    }

    static func defaultRegistry(
        config: ConfigService,
        diagnostics: DiagnosticsService,
        snippetStore: any SnippetStore = FileSnippetStore(),
        usageRanking: UsageRankingStore
    ) -> CommandRegistry {
        return CommandRegistry(
            providers: [
                AppSearchProvider(diagnostics: diagnostics),
                CalculatorProvider(),
                TimeConversionProvider(),
                DeveloperToolsProvider(),
                MacUtilitiesProvider(),
                TranslationProvider(),
                AIProvider(config: config, diagnostics: diagnostics),
                AppleNotesProvider(),
                BrowserProvider(),
                LibraryProvider(store: snippetStore),
                QuicklinkProvider(siteIcons: { config.current.quicklinkSiteIcons }),
                ShortcutsProvider(),
                ScriptCommandProvider(),
                FileSearchProvider(settings: { config.current.fileSearch }),
                MediaDownloadProvider(),
                SystemCommandProvider(),
                WindowManagementProvider(),
                BuiltInCommandProvider()
            ],
            usageRanking: usageRanking,
            diagnostics: diagnostics,
            configService: config
        )
    }

    func immediateResults(matching query: String) async -> [CommandResult] {
        await immediateSearchPhase(matching: query).results
    }

    func immediateSearchPhase(matching query: String) async -> CommandSearchPhase {
        if (fileProvider != nil && FileSearchProvider.isFileQuery(query)) || mediaProvider?.isActive(for: query) == true {
            return CommandSearchPhase(results: [], completedProviderIDs: [])
        }
        let config = configService?.current
        let preferences = config?.commandPreferences ?? [:]
        let sensitivity = config?.searchSensitivity ?? .medium
        let snippetInsertAsPrimary = config?.snippetExpansion.insertAsPrimary ?? true
        let (aliases, aliasKey) = cachedAliases(for: preferences)
        let activeProviders = immediateProviders.filter { $0.isActive(for: query) }
        let (providerCandidates, timings) = await providerScheduler.search(
            query: query,
            providers: activeProviders,
            aliases: aliases,
            aliasKey: aliasKey,
            sensitivity: sensitivity,
            snippetInsertAsPrimary: snippetInsertAsPrimary,
            timeout: .milliseconds(80),
            priority: .userInitiated
        )
        let isEnabled = isCommandEnabled(preferences: preferences)
        var candidates = providerCandidates.filter { isEnabled($0.result) }

        for provider in supplementalProviders {
            candidates.append(contentsOf: provider.supplementalResults(matching: query, sensitivity: sensitivity).enumerated().map { index, result in
                RankCandidate(result: result, providerID: provider.id, sourceOrder: index)
            })
        }

        return CommandSearchPhase(
            results: Array(ranker.ordered(ranker.deduplicated(candidates), query: query).prefix(Self.resultLimit(for: query))),
            completedProviderIDs: Set(timings.compactMap { timing in
                timing.status == .success ? timing.providerID : nil
            }),
            providerTimings: timings
        )
    }

    func completeResults(
        matching query: String,
        initialResults: [CommandResult],
        completedProviderIDs: Set<String> = []
    ) async -> [CommandResult] {
        let config = configService?.current
        let preferences = config?.commandPreferences ?? [:]
        if let mediaProvider {
            let links = MediaDownloadProvider.links(in: query)
            if !links.urls.isEmpty {
                return mediaProvider.results(for: links).filter(isCommandEnabled(preferences: preferences))
            }
        }
        let sensitivity = config?.searchSensitivity ?? .medium
        let snippetInsertAsPrimary = config?.snippetExpansion.insertAsPrimary ?? true
        let (aliases, aliasKey) = cachedAliases(for: preferences)
        let files = FileSearchProvider.isFileQuery(query) ? fileProvider : nil
        let providers: [CommandProvider] = files.map { [$0] } ?? self.providers.filter { provider in
            return !(provider is MediaDownloadProvider) && !completedProviderIDs.contains(provider.id) && provider.isActive(for: query)
        }
        let collectSpan = diagnostics.startSpan("search.phase2.collect")
        let (providerCandidates, timings) = await providerScheduler.search(
            query: query,
            providers: providers,
            aliases: aliases,
            aliasKey: aliasKey,
            sensitivity: sensitivity,
            snippetInsertAsPrimary: snippetInsertAsPrimary,
            timeout: .milliseconds(250),
            priority: .utility
        )
        diagnostics.endSpan(collectSpan)
        var candidates = (files == nil ? initialResults : []).enumerated().map { index, result in
            RankCandidate(result: result, providerID: "foundry.immediate", sourceOrder: index)
        }
        candidates.append(contentsOf: providerCandidates)
        var existingIDs = Set(candidates.map { $0.result.id })

        for provider in supplementalProviders where files == nil {
            candidates.append(contentsOf: provider.supplementalResults(matching: query, sensitivity: sensitivity).enumerated().compactMap { index, result in
                guard existingIDs.insert(result.id).inserted else { return nil }
                return RankCandidate(result: result, providerID: provider.id, sourceOrder: index)
            })
        }

        let rankSpan = diagnostics.startSpan("search.phase2.rank")
        let isEnabled = isCommandEnabled(preferences: preferences)
        candidates = ranker.deduplicated(candidates.filter { isEnabled($0.result) })
        logSearchTimings(timings)
        if candidates.isEmpty && files == nil {
            let fallback = await fallbackResults(for: query, sensitivity: sensitivity)
            diagnostics.endSpan(rankSpan)
            return fallback
        }
        var ordered = Array(ranker.ordered(candidates, query: query).prefix(Self.resultLimit(for: query)))
        if files == nil, ordered.allSatisfy(\.payload.isAnswer) {
            ordered += await fallbackResults(for: query, sensitivity: sensitivity)
        }
        diagnostics.endSpan(rankSpan)
        return ordered
    }

    private func fallbackResults(for query: String, sensitivity: SearchSensitivity) async -> [CommandResult] {
        let prompt = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard prompt.isEmpty == false else { return [] }
        let trailingProviderIDs: Set<String> = ["foundry.quicklinks", "foundry.files"]
        var leading: [CommandResult] = []
        var trailing: [CommandResult] = []
        for provider in providers {
            let results = (await BestEffort.attempt("\(provider.id) fallback results") {
                try await provider.fallbackResults(matching: query, sensitivity: sensitivity)
            } ?? [])
                .filter { isFallbackEligible(for: $0) && isCommandEnabled($0) }
            if trailingProviderIDs.contains(provider.id) { trailing += results } else { leading += results }
        }
        let askAI = CommandResult(
            id: "foundry.quick.\(AIRequestIdentifier.make(prompt: prompt, backend: .appleFoundationModels))",
            title: "Ask AI about \(prompt)",
            subtitle: "Open the research assistant",
            icon: CommandIcon(fallback: "AI", systemName: "sparkles"),
            payload: .aiPrompt,
            primaryAction: CommandAction(id: "ai.quick", title: "Ask AI", behavior: OpenQuickAIAction(prompt: prompt)),
            secondaryActions: []
        )
        let isQuicklink: (CommandResult) -> Bool = { if case .quicklink = $0.payload { return true }; return false }
        let groups: [FallbackKind: [CommandResult]] = [
            .suggestions: Array(leading.prefix(8)),
            .askAI: [askAI],
            .searchWeb: trailing.filter(isQuicklink),
            .searchFiles: trailing.filter { isQuicklink($0) == false },
            .define: Self.defineResult(for: prompt).map { [$0] } ?? []
        ]
        let order = (configService?.current.fallbacks ?? .default).enabledInOrder
        return Array(order.flatMap { groups[$0] ?? [] }.prefix(Self.resultLimit(for: query)))
    }

    static func defineResult(for word: String) -> CommandResult? {
        guard word.isEmpty == false, word.contains(where: \.isWhitespace) == false, word.count <= 40,
              let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return CommandResult(
            id: "foundry.define.\(word.lowercased())",
            title: "Define \u{201C}\(word)\u{201D}",
            subtitle: "Dictionary",
            icon: CommandIcon(fallback: "DI", systemName: "character.book.closed"),
            payload: .command,
            primaryAction: CommandAction(id: "define.open", title: "Open in Dictionary", behavior: OpenURLAction("dict://\(encoded)")),
            secondaryActions: []
        )
    }

    func homeResults() async -> [CommandResult] {
        let activeProviders = providers
        var allCandidates: [RankCandidate] = []
        await withTaskGroup(of: [CommandResult].self) { group in
            let deadline = ContinuousClock().now.advanced(by: .milliseconds(400))
            for provider in activeProviders {
                group.addTask {
                    let span = self.diagnostics.startSpan("home.provider.\(provider.id)")
                    defer { self.diagnostics.endSpan(span) }
                    let outcome = await self.providerScheduler.defaults(for: provider, deadline: deadline)
                    return outcome.value ?? []
                }
            }

            for await results in group {
                allCandidates.append(contentsOf: results.enumerated().map { index, result in
                    RankCandidate(result: result, providerID: "", sourceOrder: index)
                })
            }
        }

        let isEnabled = isCommandEnabled
        let sorted = ranker.ordered(allCandidates.filter { isEnabled($0.result) }, query: nil)

        let apps = sorted.filter { result in
            if case .app = result.payload { return true }
            return false
        }
        let commands = sorted.filter { result in
            if case .app = result.payload { return false }
            return true
        }

        return Array(apps.prefix(6) + commands.prefix(5))
    }

    func recordExecution(resultID: String, query: String? = nil) {
        usageRanking.recordExecution(resultID: resultID, query: query)
    }

    func hasUsage(for resultID: String) -> Bool {
        usageRanking.hasUsage(for: resultID)
    }

    func flushUsage() {
        usageRanking.flush()
    }

    /// Re-reads the usage file after a backup restore swapped it on disk.
    func reloadUsage() {
        usageRanking.reload()
    }

    func commandCatalog(forceRefresh: Bool = false) async -> CommandCatalogSnapshot {
        await catalogCache.snapshot(forceRefresh: forceRefresh, providers: providers)
    }

    func commandResult(for commandID: String) async -> CommandResult? {
        let deadline = ContinuousClock().now.advanced(by: .milliseconds(400))
        return await withTaskGroup(of: CommandResult?.self, returning: CommandResult?.self) { group in
            for provider in providers {
                group.addTask { [providerScheduler] in
                    let outcome = await providerScheduler.defaults(for: provider, deadline: deadline)
                    return outcome.value?.first { $0.id == commandID }
                }
            }

            for await result in group {
                if let result, isCommandEnabled(result) {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    private func logSearchTimings(_ timings: [ProviderSearchTiming]) {
        guard timings.isEmpty == false else { return }
        let summary = timings
            .sorted { $0.providerID < $1.providerID }
            .map { timing in
                let suffix: String
                switch timing.status {
                case .success:
                    suffix = ""
                case .timedOut:
                    suffix = " timeout"
                case .cancelled:
                    suffix = " cancelled"
                case .busy:
                    suffix = " busy"
                case let .failed(message):
                    suffix = " failed=\(message)"
                }
                return "\(timing.providerID)=\(String(format: "%.1f", timing.elapsedMilliseconds))ms\(suffix)"
            }
            .joined(separator: " ")
        diagnostics.log("Search providers: \(summary)")
    }

    private func cachedAliases(for preferences: [String: CommandPreference]) -> ([String: [String]], String) {
        guard preferences.isEmpty == false else { return ([:], "") }
        return aliasCache.withLock { cache in
            if cache.sourcePreferences == preferences {
                return (cache.customAliases, cache.aliasKey)
            }
            var customAliases: [String: [String]] = [:]
            for (commandID, preference) in preferences where preference.aliases.isEmpty == false {
                customAliases[commandID] = preference.aliases
            }
            let aliasKey = CommandProviderScheduler.makeAliasKey(for: customAliases)
            cache.sourcePreferences = preferences
            cache.customAliases = customAliases
            cache.aliasKey = aliasKey
            return (customAliases, aliasKey)
        }
    }

    /// Reads the preferences once, then answers for every result in a batch.
    private var isCommandEnabled: (CommandResult) -> Bool {
        isCommandEnabled(preferences: configService?.current.commandPreferences ?? [:])
    }

    private func isCommandEnabled(preferences: [String: CommandPreference]) -> (CommandResult) -> Bool {
        let settingsDisabled = preferences[CommandSettingsCatalog.systemSettingsID]?.isEnabled == false
        return { result in
            if settingsDisabled, CommandSettingsCatalog.isSystemSettingsPane(result.id) { return false }
            return preferences[result.id]?.isEnabled ?? true
        }
    }

    private func isFallbackEligible(for result: CommandResult) -> Bool {
        configService?.current.commandPreferences[result.id]?.fallbackEligible != false
    }

    private static func resultLimit(for query: String) -> Int {
        WindowLayoutQuery.isOverview(query) ? WindowLayoutQuery.overviewResultLimit : 12
    }

}

struct CommandSearchPhase: Sendable {
    let results: [CommandResult]
    let completedProviderIDs: Set<String>
    var providerTimings: [ProviderSearchTiming] = []
}

private actor CommandCatalogCache {
    private let scheduler: CommandProviderScheduler
    private var cachedSnapshot: CommandCatalogSnapshot?
    private var inFlight: Task<CommandCatalogSnapshot, Never>?
    private var nextGeneration = 0

    init(scheduler: CommandProviderScheduler) {
        self.scheduler = scheduler
    }

    func snapshot(forceRefresh: Bool, providers: [CommandProvider]) async -> CommandCatalogSnapshot {
        if forceRefresh == false, let cachedSnapshot {
            return cachedSnapshot
        }

        if let inFlight {
            return await inFlight.value
        }

        nextGeneration += 1
        let generation = nextGeneration
        let scheduler = scheduler
        let task = Task {
            var descriptors: [CommandDescriptor] = []
            var providerFailures: [String] = []
            let deadline = ContinuousClock().now.advanced(by: .milliseconds(400))
            await withTaskGroup(of: CatalogProviderResult.self) { group in
                for provider in providers {
                    group.addTask {
                        let outcome = await scheduler.defaults(for: provider, deadline: deadline)
                        let failure: String?
                        switch outcome.status {
                        case .success:
                            failure = nil
                        case .timedOut:
                            failure = "timed out"
                        case .cancelled:
                            failure = "cancelled"
                        case .busy:
                            failure = "busy"
                        case let .failed(message):
                            failure = message
                        }
                        return CatalogProviderResult(
                            providerID: provider.id,
                            descriptors: (outcome.value ?? []).map { $0.descriptor(providerID: provider.id) },
                            failure: failure
                        )
                    }
                }

                for await providerResult in group {
                    descriptors.append(contentsOf: providerResult.descriptors)
                    if let failure = providerResult.failure {
                        providerFailures.append("\(providerResult.providerID): \(failure)")
                    }
                }
            }

            return CommandCatalogSnapshot(
                generation: generation,
                    descriptors: descriptors.sorted { lhs, rhs in
                    lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                },
                providerFailures: providerFailures.sorted()
            )
        }
        inFlight = task
        let result = await task.value
        cachedSnapshot = result
        inFlight = nil
        return result
    }
}

private struct CatalogProviderResult: Sendable {
    let providerID: String
    let descriptors: [CommandDescriptor]
    let failure: String?
}
