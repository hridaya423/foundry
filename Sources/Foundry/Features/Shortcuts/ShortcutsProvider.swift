import Foundation
import FoundryDomain
import FoundryServices
import os

final class ShortcutsProvider: CommandProvider, Sendable {
    let id = "foundry.shortcuts"
    static let cliPath = "/usr/bin/shortcuts"

    private static let normalizedKeywords = ["shortcut"]
    private static let shortcutKeywordMask = SearchScoring.characterMask("shortcut")
    private static let inputSubtitle = "Shortcut"
    private static let normalizedInputSubtitle = SearchScoring.normalize(inputSubtitle)
    private static let defaultSubtitle = "Shortcut · type text after the name to pass it as input"
    private static let normalizedDefaultSubtitle = SearchScoring.normalize(defaultSubtitle)

    private struct IndexedShortcut: Sendable {
        let id: String
        let name: String
        let lowerPrefix: String
        let normalizedTitle: String
        let searchableMask: UInt64
        let editURL: String

        init(name: String) {
            self.id = "shortcut.\(name)"
            self.name = name
            self.lowerPrefix = name.lowercased() + " "
            let normalized = SearchScoring.normalize(name)
            self.normalizedTitle = normalized
            self.searchableMask = SearchScoring.characterMask(normalized) | ShortcutsProvider.shortcutKeywordMask
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))
            let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
            self.editURL = "shortcuts://open-shortcut?name=\(encoded)"
        }
    }

    private struct State {
        var entries: [IndexedShortcut] = []
        var refreshedAt: Date?
        var refreshing = false
    }

    private let listShortcuts: @Sendable () -> [String]?
    private let refreshInterval: TimeInterval
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(refreshInterval: TimeInterval = 60, listShortcuts: @escaping @Sendable () -> [String]? = ShortcutsProvider.listWithCLI) {
        self.refreshInterval = refreshInterval
        self.listShortcuts = listShortcuts
    }

    static func listWithCLI() -> [String]? {
        guard FileManager.default.isExecutableFile(atPath: cliPath),
              let result = ProcessRunner.runSynchronously(path: cliPath, arguments: ["list"], timeout: 5),
              result.succeeded else { return nil }
        return parse(result.stdout)
    }

    static func parse(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.isEmpty == false }
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let query = request.query.trimmingCharacters(in: .whitespaces)
        guard query.isEmpty == false else { return [] }
        let prepared = SearchScoring.PreparedQuery(query: query)
        let loweredQuery = query.lowercased()
        let entries = cachedEntries()
        guard entries.isEmpty == false else { return [] }

        var results: [CommandResult] = []
        let hasCustomAliases = request.customAliases.isEmpty == false
        for entry in entries {
            let aliases = hasCustomAliases ? (request.customAliases[entry.id] ?? []) : []
            if query.count > entry.name.count + 1, loweredQuery.hasPrefix(entry.lowerPrefix) {
                let input = query.dropFirst(entry.name.count + 1).trimmingCharacters(in: .whitespaces)
                let edit = CommandAction(id: "\(entry.id).edit", title: "Edit in Shortcuts", behavior: OpenURLAction(entry.editURL))
                results.append(CommandResult(
                    id: entry.id,
                    title: "\(entry.name) with \u{201C}\(input)\u{201D}",
                    subtitle: Self.inputSubtitle,
                    icon: CommandIcon(fallback: "SC", systemName: "square.2.layers.3d"),
                    searchAliases: aliases,
                    searchKeywords: Self.normalizedKeywords,
                    payload: .command,
                    primaryAction: CommandAction(
                        id: "\(entry.id).run-input",
                        title: "Run with Input",
                        behavior: RunShortcutAction(name: entry.name, input: .text(input))
                    ),
                    secondaryActions: [edit]
                ))
                continue
            }
            guard SearchScoring.matches(
                prepared,
                searchableMask: entry.searchableMask,
                normalizedTitle: entry.normalizedTitle,
                normalizedSubtitle: nil,
                normalizedKeywords: Self.normalizedKeywords,
                normalizedAliases: [],
                customAliases: aliases,
                sensitivity: request.sensitivity
            ) else { continue }
            let edit = CommandAction(id: "\(entry.id).edit", title: "Edit in Shortcuts", behavior: OpenURLAction(entry.editURL))
            results.append(CommandResult(
                id: entry.id,
                title: entry.name,
                subtitle: Self.defaultSubtitle,
                icon: CommandIcon(fallback: "SC", systemName: "square.2.layers.3d"),
                searchAliases: aliases,
                searchKeywords: Self.normalizedKeywords,
                normalizedSearchTitle: entry.normalizedTitle,
                normalizedSearchSubtitle: Self.normalizedDefaultSubtitle,
                normalizedSearchAliases: aliases.isEmpty ? [] : aliases.map(SearchScoring.normalize),
                normalizedSearchKeywords: Self.normalizedKeywords,
                payload: .command,
                primaryAction: CommandAction(id: "\(entry.id).run", title: "Run Shortcut", behavior: RunShortcutAction(name: entry.name)),
                secondaryActions: [
                    CommandAction(id: "\(entry.id).run-clipboard", title: "Run with Clipboard",
                        behavior: RunShortcutAction(name: entry.name, input: .clipboard)),
                    edit
                ]
            ))
        }
        return results
    }

    func cachedNames(now: Date = Date()) -> [String] {
        cachedEntries(now: now).map(\.name)
    }

    private func cachedEntries(now: Date = Date()) -> [IndexedShortcut] {
        let (current, needsRefresh) = state.withLock { state -> ([IndexedShortcut], Bool) in
            let stale = state.refreshedAt.map { now.timeIntervalSince($0) >= refreshInterval } ?? true
            guard stale, state.refreshing == false else { return (state.entries, false) }
            state.refreshing = true
            return (state.entries, true)
        }
        if needsRefresh {
            Task.detached(priority: .utility) { [weak self] in self?.refresh() }
        }
        return current
    }

    func refresh() {
        let listed = listShortcuts()
        let indexed = listed?.map(IndexedShortcut.init)
        state.withLock { state in
            if let indexed { state.entries = indexed }
            state.refreshedAt = Date()
            state.refreshing = false
        }
    }
}
