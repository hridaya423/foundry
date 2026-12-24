import AppKit
import Foundation
import FoundryDomain
import FoundryServices
import SQLite3
import os

final class BrowserProvider: CommandProvider, Sendable {
    let id = "foundry.browsers"

    var searchPolicy: CommandProviderSearchPolicy {
        CommandProviderSearchPolicy(tier: .deferred, includesSupplementalResults: true)
    }

    func isActive(for query: String) -> Bool {
        BrowserSearchRequest(query: query).isBrowserIntent
    }

    private let homeDirectory: URL
    private let liveTabsCache: BrowserLiveTabsCache
    private let recordsCache = BrowserRecordsCache()
    private let recordsLoadGate = BrowserRecordsLoadGate()

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, liveTabsCacheLifetime: TimeInterval = 10) {
        self.homeDirectory = homeDirectory
        self.liveTabsCache = BrowserLiveTabsCache(lifetime: liveTabsCacheLifetime)
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let browserRequest = BrowserSearchRequest(query: request.query)
        guard browserRequest.isBrowserIntent else { return [] }

        let sources: [BrowserSource] = browserRequest.browser.map { [$0] } ?? BrowserSource.allCases.filter(\.isInstalled)
        guard sources.isEmpty == false else { return [] }

        let prepared = SearchScoring.PreparedQuery(query: browserRequest.search)
        let includeAll = browserRequest.search.isEmpty
        let sensitivity = request.sensitivity

        if sources.count == 1, let source = sources.first {
            let loaded = await fetchRecords(for: source, kind: browserRequest.kind)
            guard Task.isCancelled == false else { return [] }
            return loaded
                .filter { includeAll || $0.matches(prepared, sensitivity: sensitivity) }
                .map(makeResult)
        }

        let matchedBuckets = await withTaskGroup(of: (Int, [BrowserRecord]).self, returning: [[BrowserRecord]].self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask { [self] in
                    guard Task.isCancelled == false else { return (index, []) }
                    let loaded = await self.fetchRecords(for: source, kind: browserRequest.kind)
                    guard Task.isCancelled == false else { return (index, []) }
                    let filtered = includeAll
                        ? loaded
                        : loaded.filter { $0.matches(prepared, sensitivity: sensitivity) }
                    return (index, filtered)
                }
            }
            var buckets = Array(repeating: [BrowserRecord](), count: sources.count)
            for await (index, matched) in group {
                buckets[index] = matched
            }
            return buckets
        }

        guard Task.isCancelled == false else { return [] }
        return matchedBuckets.flatMap { $0 }.map(makeResult)
    }

    func defaultResults() async -> [CommandResult] {
        return BrowserSource.allCases.filter(\.isInstalled).map(browserLaunchResult)
    }

    func cachedResults(matching query: String, sensitivity: SearchSensitivity = .medium) -> [CommandResult] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard search.count >= 2, let tabs = liveTabsCache.value(for: selectedMainBrowser) else { return [] }
        let prepared = SearchScoring.PreparedQuery(query: search)
        return tabs.filter { $0.matches(prepared, sensitivity: sensitivity) }.prefix(50).map(makeResult)
    }

    func supplementalResults(matching query: String, sensitivity: SearchSensitivity) -> [CommandResult] {
        cachedResults(matching: query, sensitivity: sensitivity)
    }

    func fallbackResults(matching query: String, sensitivity: SearchSensitivity = .medium) async -> [CommandResult] {
        let request = BrowserSearchRequest(query: query)
        guard request.isBrowserIntent, request.search.count >= 2 else { return [] }
        let source = selectedMainBrowser
        let prepared = SearchScoring.PreparedQuery(query: request.search)
        let loaded = await fetchRecords(for: source, kind: nil)
        guard Task.isCancelled == false else { return [] }
        return loaded
            .filter { $0.matches(prepared, sensitivity: sensitivity) }
            .prefix(50)
            .map(makeResult)
    }

    private func fetchRecords(for source: BrowserSource, kind: BrowserRecordKind?) async -> [BrowserRecord] {
        guard Task.isCancelled == false else { return [] }
        if kind == .tab { return liveTabs(for: source) }
        if let kind { return records(for: source, kind: kind) }

        if source == .firefox {
            async let tabs = liveTabsAsync(for: source)
            async let durable = firefoxHistoryAndBookmarksAsync()
            let (tabRecords, durableRecords) = await (tabs, durable)
            return tabRecords + durableRecords
        }

        async let tabs = liveTabsAsync(for: source)
        async let historyRecords = cachedRecordsAsync(for: source, kind: .history)
        async let bookmarkRecords = cachedRecordsAsync(for: source, kind: .bookmark)
        let (tabRecords, historyLoaded, bookmarkLoaded) = await (tabs, historyRecords, bookmarkRecords)
        return tabRecords + historyLoaded + bookmarkLoaded
    }

    private func liveTabsAsync(for source: BrowserSource) async -> [BrowserRecord] {
        guard Task.isCancelled == false else { return [] }
        return liveTabs(for: source)
    }

    private func cachedRecordsAsync(for source: BrowserSource, kind: BrowserRecordKind) async -> [BrowserRecord] {
        guard Task.isCancelled == false else { return [] }
        return records(for: source, kind: kind)
    }

    private func firefoxHistoryAndBookmarksAsync() async -> [BrowserRecord] {
        guard Task.isCancelled == false else { return [] }
        return firefoxHistoryAndBookmarks()
    }

    private func records(for source: BrowserSource, kind: BrowserRecordKind?) -> [BrowserRecord] {
        if kind == .tab { return liveTabs(for: source) }
        if kind == nil {
            if source == .firefox {
                return liveTabs(for: source) + firefoxHistoryAndBookmarks()
            }
            return liveTabs(for: source)
                + records(for: source, kind: .history)
                + records(for: source, kind: .bookmark)
        }
        let cacheKey = BrowserRecordsCache.Key(source: source, kind: kind)
        if let cached = recordsCache.value(for: cacheKey) {
            return cached
        }
        return recordsLoadGate.withLock(for: cacheKey) {
            if let cached = recordsCache.value(for: cacheKey) {
                return cached
            }
            return loadRecords(for: source, kind: kind)
        }
    }

    private func firefoxHistoryAndBookmarks() -> [BrowserRecord] {
        let historyKey = BrowserRecordsCache.Key(source: .firefox, kind: .history)
        let bookmarkKey = BrowserRecordsCache.Key(source: .firefox, kind: .bookmark)
        let cachedHistory = recordsCache.value(for: historyKey)
        let cachedBookmarks = recordsCache.value(for: bookmarkKey)
        if let cachedHistory, let cachedBookmarks {
            return cachedHistory + cachedBookmarks
        }
        if let cachedHistory {
            return cachedHistory + records(for: .firefox, kind: .bookmark)
        }
        if let cachedBookmarks {
            return records(for: .firefox, kind: .history) + cachedBookmarks
        }

        return recordsLoadGate.withLock(for: historyKey) {
            recordsLoadGate.withLock(for: bookmarkKey) {
                let lockedHistory = recordsCache.value(for: historyKey)
                let lockedBookmarks = recordsCache.value(for: bookmarkKey)
                if let lockedHistory, let lockedBookmarks {
                    return lockedHistory + lockedBookmarks
                }
                var allHistory: [BrowserRecord] = []
                var allBookmarks: [BrowserRecord] = []
                for database in BrowserSource.firefox.historyDatabases(in: homeDirectory) {
                    let databaseName = database.lastPathComponent
                    let loaded = LocalSQLite.withDatabase(at: database) { db -> LocalSQLite.StepOutcome<([BrowserRecord], [BrowserRecord])> in
                        let historyRows: [BrowserRecord]
                        if lockedHistory != nil {
                            historyRows = []
                        } else {
                            switch Self.readFirefoxHistory(db: db, databaseName: databaseName) {
                            case .success(let rows): historyRows = rows
                            case .busyOrLocked: return .busyOrLocked
                            case .failed: historyRows = []
                            }
                        }

                        let bookmarkRows: [BrowserRecord]
                        if lockedBookmarks != nil {
                            bookmarkRows = []
                        } else {
                            switch Self.readFirefoxBookmarks(db: db) {
                            case .success(let rows): bookmarkRows = rows
                            case .busyOrLocked: return .busyOrLocked
                            case .failed: bookmarkRows = []
                            }
                        }
                        return .success((historyRows, bookmarkRows))
                    }
                    if let (historyRows, bookmarkRows) = loaded {
                        allHistory.append(contentsOf: historyRows)
                        allBookmarks.append(contentsOf: bookmarkRows)
                    }
                }
                let finalHistory = lockedHistory ?? allHistory
                let finalBookmarks = lockedBookmarks ?? allBookmarks
                if lockedHistory == nil { recordsCache.store(finalHistory, for: historyKey) }
                if lockedBookmarks == nil { recordsCache.store(finalBookmarks, for: bookmarkKey) }
                return finalHistory + finalBookmarks
            }
        }
    }

    private func loadRecords(for source: BrowserSource, kind: BrowserRecordKind?) -> [BrowserRecord] {
        let cacheKey = BrowserRecordsCache.Key(source: source, kind: kind)
        if let cached = recordsCache.value(for: cacheKey) {
            return cached
        }
        var records: [BrowserRecord] = []
        if kind == .tab { records += liveTabs(for: source) }
        if kind == .history { records += history(for: source) }
        if kind == .bookmark { records += bookmarks(for: source) }
        recordsCache.store(records, for: cacheKey)
        return records
    }

    private func history(for source: BrowserSource) -> [BrowserRecord] {
        source.historyDatabases(in: homeDirectory).flatMap { database -> [BrowserRecord] in
            let databaseName = database.lastPathComponent
            return LocalSQLite.withDatabase(at: database) { db -> LocalSQLite.StepOutcome<[BrowserRecord]> in
                switch source {
                case .firefox:
                    return Self.readFirefoxHistory(db: db, databaseName: databaseName)
                case .safari:
                    let sql = """
                        SELECT hi.id, hv.title, hi.url \
                        FROM history_visits hv JOIN history_items hi ON hi.id = hv.history_item \
                        ORDER BY hv.visit_time DESC
                        """
                    return Self.readHistoryRecords(
                        db: db,
                        sql: sql,
                        source: .safari,
                        databaseName: databaseName,
                        deduplicate: true
                    )
                default:
                    let sql = """
                        SELECT u.id, u.title, u.url \
                        FROM visits v JOIN urls u ON u.id = v.url \
                        ORDER BY v.visit_time DESC
                        """
                    return Self.readHistoryRecords(
                        db: db,
                        sql: sql,
                        source: source,
                        databaseName: databaseName,
                        deduplicate: true
                    )
                }
            } ?? []
        }
    }

    private static func readFirefoxHistory(
        db: OpaquePointer,
        databaseName: String,
        limit: Int = 2000
    ) -> LocalSQLite.StepOutcome<[BrowserRecord]> {
        let indexedSQL = """
            SELECT p.id, p.title, p.url \
            FROM moz_places p \
            WHERE p.last_visit_date IS NOT NULL \
            ORDER BY p.last_visit_date DESC \
            LIMIT \(limit)
            """
        let primary = readHistoryRecords(
            db: db,
            sql: indexedSQL,
            source: .firefox,
            databaseName: databaseName,
            limit: limit,
            deduplicate: false
        )
        switch primary {
        case .success(let records) where records.isEmpty == false:
            return .success(records)
        case .busyOrLocked:
            return .busyOrLocked
        case .success, .failed:
            let fallbackSQL = """
                SELECT p.id, p.title, p.url \
                FROM moz_historyvisits v JOIN moz_places p ON p.id = v.place_id \
                ORDER BY v.visit_date DESC
                """
            return readHistoryRecords(
                db: db,
                sql: fallbackSQL,
                source: .firefox,
                databaseName: databaseName,
                limit: limit,
                deduplicate: true
            )
        }
    }

    private static func readHistoryRecords(
        db: OpaquePointer,
        sql: String,
        source: BrowserSource,
        databaseName: String,
        limit: Int = 2000,
        deduplicate: Bool
    ) -> LocalSQLite.StepOutcome<[BrowserRecord]> {
        var seenIDs = Set<Int64>()
        if deduplicate { seenIDs.reserveCapacity(limit) }
        var seenFallbackIDs = Set<String>()
        var uniqueCount = 0
        return LocalSQLite.queryRows(db: db, sql: sql, limit: limit) { statement, stop in
            let idString: String
            if sqlite3_column_type(statement, 0) == SQLITE_INTEGER {
                let rowID = sqlite3_column_int64(statement, 0)
                if deduplicate {
                    guard seenIDs.insert(rowID).inserted else { return nil }
                }
                uniqueCount += 1
                if uniqueCount >= limit { stop = true }
                idString = String(rowID)
            } else {
                let rawID = LocalSQLite.columnText(statement, index: 0)
                let fallbackKey = rawID.isEmpty ? LocalSQLite.columnText(statement, index: 2) : rawID
                if deduplicate {
                    guard seenFallbackIDs.insert(fallbackKey).inserted else { return nil }
                }
                uniqueCount += 1
                if uniqueCount >= limit { stop = true }
                idString = fallbackKey
            }

            let urlString = LocalSQLite.columnText(statement, index: 2)
            guard urlString.isEmpty == false,
                  let parsedURL = URL(string: urlString),
                  parsedURL.scheme != nil else { return nil }
            let rawTitle = LocalSQLite.columnText(statement, index: 1)
            let title = rawTitle.isEmpty ? urlString : rawTitle
            return BrowserRecord(
                id: "history-\(source.rawValue)-\(databaseName)-\(idString)",
                kind: .history,
                browser: source,
                title: title,
                url: parsedURL
            )
        }
    }

    private static func readFirefoxBookmarks(db: OpaquePointer) -> LocalSQLite.StepOutcome<[BrowserRecord]> {
        let sql = """
            SELECT b.title, p.url \
            FROM moz_bookmarks b JOIN moz_places p ON p.id = b.fk \
            WHERE b.type = 1 AND p.url IS NOT NULL \
            LIMIT 500
            """
        return LocalSQLite.queryRows(db: db, sql: sql, limit: 500) { statement, _ in
            let urlString = LocalSQLite.columnText(statement, index: 1)
            guard urlString.isEmpty == false else { return nil }
            let title = LocalSQLite.columnText(statement, index: 0)
            return makeBookmark(ParsedBookmark(title: title, url: urlString), source: .firefox)
        }
    }

    private func bookmarks(for source: BrowserSource) -> [BrowserRecord] {
        switch source {
        case .safari:
            return source.bookmarkFiles(in: homeDirectory).flatMap { file in
                guard let object = NSDictionary(contentsOf: file) else { return [BrowserRecord]() }
                return SafariBookmarkParser.parse(object).compactMap { Self.makeBookmark($0, source: source) }
            }
        case .firefox:
            return source.bookmarkFiles(in: homeDirectory).flatMap { file in
                LocalSQLite.withDatabase(at: file) { db in
                    Self.readFirefoxBookmarks(db: db)
                } ?? []
            }
        default:
            return source.bookmarkFiles(in: homeDirectory).flatMap { file in
                let object = (BestEffort.attempt("read bookmarks \(file.lastPathComponent)") {
                    try JSONSerialization.jsonObject(with: Data(contentsOf: file))
                })
                guard let object else { return [BrowserRecord]() }
                return ChromeBookmarkParser.parse(object).compactMap { Self.makeBookmark($0, source: source) }
            }
        }
    }

    private static func makeBookmark(_ bookmark: ParsedBookmark, source: BrowserSource) -> BrowserRecord? {
        guard let url = URL(string: bookmark.url), url.scheme != nil else { return nil }
        return BrowserRecord(
            id: "bookmark-\(source.rawValue)-\(bookmark.url)",
            kind: .bookmark,
            browser: source,
            title: bookmark.title.isEmpty ? bookmark.url : bookmark.title,
            url: url
        )
    }

    private func liveTabs(for source: BrowserSource) -> [BrowserRecord] {
        if let cached = liveTabsCache.value(for: source) { return cached }
        if source == .firefox {
            let records = firefoxSessionTabs()
            liveTabsCache.store(records, for: source)
            return records
        }
        guard source.supportsAppleScriptTabs else { return [] }
        guard NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == source.applicationBundleIdentifier || $0.localizedName == source.applicationName
        }) else { return [] }
        let script: String
        switch source {
        case .safari:
            script = "function run() { const app = Application('Safari'); return JSON.stringify(app.windows().flatMap(w => w.tabs().map(t => " +
                "({title: t.name(), url: t.url()})))); }"
        default:
            script = "function run() { const app = Application('\(source.applicationName)'); return JSON.stringify(app.windows().flatMap(w => " +
                "w.tabs().map(t => ({title: t.title(), url: t.url()})))); }"
        }
        guard let output = runOSAScript(script), let data = output.data(using: .utf8) else { return [] }
        let tabs = (BestEffort.attempt("decode \(source.rawValue) live tabs") {
            try JSONDecoder().decode([LiveTab].self, from: data)
        })
        guard let tabs else { return [] }
        let records: [BrowserRecord] = tabs.compactMap { tab in
            guard let url = URL(string: tab.url), url.scheme != nil else { return nil }
            return BrowserRecord(
                id: "tab-\(source.rawValue)-\(tab.url)",
                kind: .tab,
                browser: source,
                title: tab.title.isEmpty ? tab.url : tab.title,
                url: url
            )
        }
        liveTabsCache.store(records, for: source)
        return records
    }

    private func firefoxSessionTabs() -> [BrowserRecord] {
        if let liveTabs = firefoxNativeTabs(), liveTabs.isEmpty == false {
            return liveTabs
        }
        return BrowserSource.firefox.sessionStoreFiles(in: homeDirectory).flatMap { candidates in
            let current = candidates.lazy.compactMap { file in
                (BestEffort.attempt("read Firefox session \(file.lastPathComponent)") { FirefoxSessionParser.parse(try Data(contentsOf: file)) } ?? nil)
                    .map { (file, $0) }
            }.first
            guard let (file, session) = current else { return [BrowserRecord]() }
            return session.tabs.enumerated().compactMap { index, tab in
                guard let url = URL(string: tab.url), url.scheme != nil else { return nil }
                return BrowserRecord(
                    id: "tab-firefox-\(file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent)-\(index)-\(tab.url)",
                    kind: .tab,
                    browser: .firefox,
                    title: tab.title.isEmpty ? tab.url : tab.title,
                    url: url
                )
            }
        }
    }

    private func firefoxNativeTabs() -> [BrowserRecord]? {
        let file = FirefoxNativeTabsStore.url(home: homeDirectory)
        guard let values = file.fileResourceValues([.contentModificationDateKey]),
              let modifiedAt = values.contentModificationDate,
              Date().timeIntervalSince(modifiedAt) < 600 else { return nil }
        let payload = (BestEffort.attempt("read Firefox live tabs") {
            try JSONDecoder().decode(FirefoxLiveTabs.self, from: Data(contentsOf: file))
        })
        guard let payload else { return nil }
        return payload.tabs.enumerated().compactMap { index, tab in
            guard let url = URL(string: tab.url), url.scheme != nil else { return nil }
            return BrowserRecord(
                id: "tab-firefox-live-\(index)-\(tab.url)",
                kind: .tab,
                browser: .firefox,
                title: tab.title.isEmpty ? tab.url : tab.title,
                url: url
            )
        }
    }

    private func runOSAScript(_ script: String) -> String? {
        guard let result = ProcessRunner.runSynchronously(
            path: "/usr/bin/osascript",
            arguments: ["-l", "JavaScript", "-e", script],
            timeout: 2,
            outputLimit: 4 * 1024 * 1024
        ), result.succeeded else { return nil }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeResult(_ record: BrowserRecord) -> CommandResult {
        let route: SearchRoute
        switch record.kind {
        case .tab: route = .browserTab
        case .bookmark: route = .browserBookmark
        case .history: route = .browserHistory
        }
        return CommandResult(
            id: "browser.\(record.id)",
            title: record.title,
            subtitle: record.subtitle,
            icon: CommandIcon(fallback: record.browser.abbreviation, systemName: record.icon),
            route: route,
            payload: .url(record.url),
            primaryAction: CommandAction(
                id: "browser.open.\(record.id)",
                title: "Open in \(record.browser.displayName)",
                behavior: RunProcessAction(
                    path: "/usr/bin/open",
                    arguments: ["-a", record.browser.applicationName, record.url.absoluteString]
                )
            ),
            secondaryActions: [CommandAction(id: "browser.copy.\(record.id)", title: "Copy URL", behavior: CopyToClipboardAction(record.url.absoluteString))]
        )
    }

    private func browserLaunchResult(_ browser: BrowserSource) -> CommandResult {
        CommandResult(
            id: "foundry.browser.\(browser.rawValue)",
            title: browser.displayName,
            subtitle: "Search tabs, history, and bookmarks with: \(browser.rawValue) <text>",
            icon: CommandIcon(fallback: browser.abbreviation, systemName: "globe"),
            payload: .command,
            primaryAction: CommandAction(
                id: "foundry.browser.launch.\(browser.rawValue)",
                title: "Open",
                behavior: RunProcessAction(path: "/usr/bin/open", arguments: ["-a", browser.applicationName])
            ),
            secondaryActions: []
        )
    }

    private var selectedMainBrowser: BrowserSource {
        LocalStateStore.shared.get(\.mainBrowser).flatMap(BrowserSource.init(rawValue:)) ?? .safari
    }
}

struct BrowserSearchRequest {
    let search: String
    let browser: BrowserSource?
    let kind: BrowserRecordKind?
    let isBrowserIntent: Bool

    init(query: String) {
        var value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = value.lowercased()
        browser = BrowserSource.allCases.first { lowercased.hasPrefix($0.rawValue + " ") || lowercased == $0.rawValue }
        if let browser { value = String(value.dropFirst(browser.rawValue.count)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let lowerValue = value.lowercased()
        if lowerValue.hasPrefix("tabs ") || lowerValue == "tabs" || lowerValue.hasPrefix("tab ") || lowerValue == "tab" {
            kind = .tab
            value = String(value.drop { $0 != " " }).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if lowerValue.hasPrefix("history ") || lowerValue == "history" {
            kind = .history
            value = String(value.drop { $0 != " " }).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if lowerValue.hasPrefix("bookmarks ") || lowerValue == "bookmarks" || lowerValue.hasPrefix("bookmark ") {
            kind = .bookmark
            value = String(value.drop { $0 != " " }).trimmingCharacters(in: .whitespacesAndNewlines)
        } else { kind = nil }
        search = value.lowercased()
        isBrowserIntent = kind != nil || (browser != nil && search.isEmpty == false)
    }
}

enum BrowserSource: String, CaseIterable, Sendable, Hashable {
    case safari, chrome, firefox, arc, dia, helium, brave, edge, vivaldi, opera, operaGX, chromium, duckduckgo, orion, mullvad, tor, yandex, zen

    var displayName: String { rawValue.capitalized }
    var normalizedDisplayName: String { rawValue.lowercased() }
    var displayNameMask: UInt64 { SearchScoring.characterMask(normalizedDisplayName) }
    var abbreviation: String {
        switch self {
        case .safari: "SF"
        case .firefox: "FF"
        case .chrome: "CH"
        case .arc: "AR"
        case .dia: "DI"
        case .helium: "HE"
        case .brave: "BR"
        case .edge: "ED"
        case .vivaldi: "VI"
        case .opera: "OP"
        case .chromium: "CR"
        case .operaGX: "OG"
        case .duckduckgo: "DD"
        case .orion: "OR"
        case .mullvad: "MU"
        case .tor: "TO"
        case .yandex: "YA"
        case .zen: "ZE"
        }
    }

    var applicationName: String {
        switch self {
        case .safari: "Safari"
        case .chrome: "Google Chrome"
        case .firefox: "Firefox"
        case .arc: "Arc"
        case .dia: "Dia"
        case .helium: "Helium"
        case .brave: "Brave Browser"
        case .edge: "Microsoft Edge"
        case .vivaldi: "Vivaldi"
        case .opera: "Opera"
        case .chromium: "Chromium"
        case .operaGX: "Opera GX"
        case .duckduckgo: "DuckDuckGo"
        case .orion: "Orion"
        case .mullvad: "Mullvad Browser"
        case .tor: "Tor Browser"
        case .yandex: "Yandex"
        case .zen: "Zen"
        }
    }

    var applicationBundleIdentifier: String {
        switch self {
        case .safari: "com.apple.Safari"
        case .chrome: "com.google.Chrome"
        case .firefox: "org.mozilla.firefox"
        case .arc: "company.thebrowser.Browser"
        case .dia: "company.thebrowser.dia"
        case .helium: "net.imput.helium"
        case .brave: "com.brave.Browser"
        case .edge: "com.microsoft.edgemac"
        case .vivaldi: "com.vivaldi.Vivaldi"
        case .opera: "com.operasoftware.Opera"
        case .chromium: "org.chromium.Chromium"
        case .operaGX: "com.operasoftware.OperaGX"
        case .duckduckgo: "com.duckduckgo.macos.browser"
        case .orion: "com.kagi.Orion"
        case .mullvad: "net.mullvad.mullvadbrowser"
        case .tor: "org.torproject.torbrowser"
        case .yandex: "ru.yandex.desktop.yandex-browser"
        case .zen: "app.zen-browser.zen"
        }
    }

    var isInstalled: Bool {
        BrowserInstallCache.isInstalled(self) {
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: applicationBundleIdentifier) != nil { return true }
            let roots = [
                URL(fileURLWithPath: "/Applications"),
                URL(fileURLWithPath: "/System/Applications"),
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            ]
            return roots.contains { root in
                FileManager.default.fileExists(atPath: root.appendingPathComponent("\(applicationName).app").path)
            }
        }
    }

    var supportsAppleScriptTabs: Bool { self != .firefox }

    private var dataRoots: [String] {
        switch self {
        case .safari: []
        case .chrome: ["Library/Application Support/Google/Chrome"]
        case .firefox: ["Library/Application Support/Firefox/Profiles"]
        case .arc: ["Library/Application Support/Arc/User Data"]
        case .dia: ["Library/Application Support/Dia/User Data", "Library/Application Support/Dia"]
        case .helium: ["Library/Application Support/net.imput.helium", "Library/Application Support/Helium"]
        case .brave: ["Library/Application Support/BraveSoftware/Brave-Browser"]
        case .edge: ["Library/Application Support/Microsoft Edge"]
        case .vivaldi: ["Library/Application Support/Vivaldi"]
        case .opera: ["Library/Application Support/com.operasoftware.Opera"]
        case .chromium: ["Library/Application Support/Chromium"]
        case .operaGX: ["Library/Application Support/com.operasoftware.OperaGX"]
        case .duckduckgo: ["Library/Application Support/DuckDuckGo"]
        case .orion: ["Library/Application Support/Orion"]
        case .mullvad: ["Library/Application Support/Mullvad Browser"]
        case .tor: ["Library/Application Support/TorBrowser-Data"]
        case .yandex: ["Library/Application Support/Yandex/YandexBrowser"]
        case .zen: ["Library/Application Support/zen"]
        }
    }

    func historyDatabases(in home: URL) -> [URL] {
        if self == .safari { return existing([home.appendingPathComponent("Library/Safari/History.db")]) }
        return profileDirectories(in: home).map { $0.appendingPathComponent("places.sqlite") }.filter { FileManager.default.fileExists(
            atPath: $0.path) || self != .firefox }.compactMap { file in
            let history = self == .firefox ? file : file.deletingLastPathComponent().appendingPathComponent("History")
            return FileManager.default.fileExists(atPath: history.path) ? history : nil
        }
    }

    func bookmarkFiles(in home: URL) -> [URL] {
        if self == .safari { return existing([home.appendingPathComponent("Library/Safari/Bookmarks.plist")]) }
        if self == .firefox { return historyDatabases(in: home) }
        return profileDirectories(in: home).map { $0.appendingPathComponent("Bookmarks") }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Each profile's session files, newest first: only the first that parses holds the open tabs.
    func sessionStoreFiles(in home: URL) -> [[URL]] {
        guard self == .firefox else { return [] }
        return profileDirectories(in: home).map { profile in
            let backup = profile.appendingPathComponent("sessionstore-backups")
            let preferred = [
                backup.appendingPathComponent("recovery.jsonlz4"),
                backup.appendingPathComponent("recovery.baklz4"),
                profile.appendingPathComponent("sessionstore.jsonlz4"),
                backup.appendingPathComponent("previous.jsonlz4"),
                profile.appendingPathComponent("sessionstore.js"),
                backup.appendingPathComponent("recovery.js"),
                backup.appendingPathComponent("recovery.bak"),
                backup.appendingPathComponent("previous.js")
            ]
            let upgradeBackups = (FileManager.default.contentsOfDirectoryIfPresent(
                at: backup,
                keys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ))?
                .filter { $0.lastPathComponent.hasPrefix("upgrade.jsonlz4-") }
                .sorted { lhs, rhs in
                    let left = lhs.fileResourceValues([.contentModificationDateKey])?.contentModificationDate ?? .distantPast
                    let right = rhs.fileResourceValues([.contentModificationDateKey])?.contentModificationDate ?? .distantPast
                    return left > right
                } ?? []
            return (preferred + upgradeBackups).filter { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    private func profileDirectories(in home: URL) -> [URL] {
        dataRoots.flatMap { root in
            let directory = home.appendingPathComponent(root)
            guard FileManager.default.fileExists(atPath: directory.path) else { return [URL]() }
            guard let children = FileManager.default.contentsOfDirectoryIfPresent(
                at: directory,
                keys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return [URL]() }
            let profiles = children.filter { $0.fileResourceValues([.isDirectoryKey])?.isDirectory == true }
            if profiles.isEmpty { return [directory] }
            return profiles
        }
    }

    private func existing(_ urls: [URL]) -> [URL] {
        urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}

enum BrowserRecordKind: Sendable, Equatable, Hashable { case tab, history, bookmark }

private enum BrowserInstallCache {
    private struct Entry {
        let checkedAt: Date
        let installed: Bool
    }

    private static let lifetime: TimeInterval = 30
    private static let entries = OSAllocatedUnfairLock<[BrowserSource: Entry]>(initialState: [:])

    static func isInstalled(_ source: BrowserSource, probe: () -> Bool) -> Bool {
        let now = Date()
        if let cached = entries.withLock({ entries -> Bool? in
            guard let entry = entries[source], now.timeIntervalSince(entry.checkedAt) < lifetime else {
                return nil
            }
            return entry.installed
        }) {
            return cached
        }
        let installed = probe()
        entries.withLock { $0[source] = Entry(checkedAt: now, installed: installed) }
        return installed
    }
}

private final class BrowserLiveTabsCache: Sendable {
    private struct Entry {
        let createdAt: Date
        var accessOrder: UInt64
        let records: [BrowserRecord]
    }

    private struct State {
        var entries: [BrowserSource: Entry] = [:]
        var nextOrder: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let lifetime: TimeInterval
    private let maxEntries: Int

    init(lifetime: TimeInterval, maxEntries: Int = 8) {
        self.lifetime = lifetime
        self.maxEntries = max(1, maxEntries)
    }

    func value(for source: BrowserSource) -> [BrowserRecord]? {
        let now = Date()
        return state.withLock { state in
            guard var entry = state.entries[source], now.timeIntervalSince(entry.createdAt) < lifetime else {
                state.entries[source] = nil
                return nil
            }
            state.nextOrder &+= 1
            entry.accessOrder = state.nextOrder
            state.entries[source] = entry
            return entry.records
        }
    }

    func store(_ records: [BrowserRecord], for source: BrowserSource) {
        let now = Date()
        state.withLock { state in
            state.entries = state.entries.filter { now.timeIntervalSince($0.value.createdAt) < lifetime }
            state.nextOrder &+= 1
            state.entries[source] = Entry(createdAt: now, accessOrder: state.nextOrder, records: records)
            while state.entries.count > maxEntries {
                guard let victim = state.entries
                    .filter({ $0.key != source })
                    .min(by: { $0.value.accessOrder < $1.value.accessOrder })?.key else { break }
                state.entries.removeValue(forKey: victim)
            }
        }
    }
}

final class BrowserRecordsLoadGate: Sendable {
    private let locks = OSAllocatedUnfairLock<[BrowserRecordsCache.Key: NSLock]>(initialState: [:])

    func withLock<T>(for key: BrowserRecordsCache.Key, _ body: () -> T) -> T {
        let keyLock = locks.withLock { locks in
            let keyLock = locks[key] ?? NSLock()
            locks[key] = keyLock
            return keyLock
        }

        keyLock.lock()
        defer { keyLock.unlock() }
        return body()
    }
}

final class BrowserRecordsCache: Sendable {
    struct Key: Hashable, Sendable {
        let source: BrowserSource
        let kind: BrowserRecordKind?
    }

    private struct Entry {
        let createdAt: Date
        var accessOrder: UInt64
        let records: [BrowserRecord]
    }

    private struct State {
        var entries: [Key: Entry] = [:]
        var nextOrder: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let lifetime: TimeInterval
    private let maxEntries: Int

    init(lifetime: TimeInterval = 60, maxEntries: Int = 8) {
        self.lifetime = lifetime
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int {
        state.withLock { $0.entries.count }
    }

    func value(for key: Key) -> [BrowserRecord]? {
        let now = Date()
        return state.withLock { state in
            guard var entry = state.entries[key], now.timeIntervalSince(entry.createdAt) < lifetime else {
                state.entries[key] = nil
                return nil
            }
            state.nextOrder &+= 1
            entry.accessOrder = state.nextOrder
            state.entries[key] = entry
            return entry.records
        }
    }

    func store(_ records: [BrowserRecord], for key: Key) {
        let now = Date()
        state.withLock { state in
            state.entries = state.entries.filter { now.timeIntervalSince($0.value.createdAt) < lifetime }
            state.nextOrder &+= 1
            state.entries[key] = Entry(createdAt: now, accessOrder: state.nextOrder, records: records)
            while state.entries.count > maxEntries {
                guard let victim = state.entries
                    .filter({ $0.key != key })
                    .min(by: { $0.value.accessOrder < $1.value.accessOrder })?.key else { break }
                state.entries.removeValue(forKey: victim)
            }
        }
    }
}

struct BrowserRecord: Sendable {
    private static let historyMask = SearchScoring.characterMask("history")
    private static let bookmarkMask = SearchScoring.characterMask("bookmark")
    private static let openTabMask = SearchScoring.characterMask("open tab")

    let id: String
    let kind: BrowserRecordKind
    let browser: BrowserSource
    let title: String
    let url: URL
    let normalizedTitle: String
    let normalizedURL: String
    let titleMask: UInt64
    let urlMask: UInt64

    var searchableMask: UInt64 {
        let subtitleMask: UInt64
        switch kind {
        case .history: subtitleMask = Self.historyMask
        case .bookmark: subtitleMask = Self.bookmarkMask | browser.displayNameMask
        case .tab: subtitleMask = Self.openTabMask | browser.displayNameMask
        }
        return titleMask | urlMask | subtitleMask
    }

    var subtitle: String {
        switch kind {
        case .history: "History - \(url.absoluteString)"
        case .bookmark: "Bookmark - \(browser.displayName)"
        case .tab: "Open tab - \(browser.displayName)"
        }
    }

    var icon: String {
        switch kind {
        case .history: "clock.arrow.circlepath"
        case .bookmark: "bookmark"
        case .tab: "rectangle.on.rectangle"
        }
    }

    init(id: String, kind: BrowserRecordKind, browser: BrowserSource, title: String, url: URL) {
        self.id = id
        self.kind = kind
        self.browser = browser
        self.title = title
        self.url = url

        let urlString = url.absoluteString
        let (normalizedURL, urlMask) = Self.normalizeAndMask(urlString)
        let (normalizedTitle, titleMask) = title == urlString
            ? (normalizedURL, urlMask)
            : Self.normalizeAndMask(title)

        self.normalizedTitle = normalizedTitle
        self.normalizedURL = normalizedURL
        self.titleMask = titleMask
        self.urlMask = urlMask
    }

    init(
        id: String,
        kind: BrowserRecordKind,
        browser: BrowserSource,
        title: String,
        subtitle: String,
        url: URL,
        icon: String
    ) {
        self.init(id: id, kind: kind, browser: browser, title: title, url: url)
    }

    func matches(_ query: SearchScoring.PreparedQuery, sensitivity: SearchSensitivity = .medium) -> Bool {
        guard query.normalized.isEmpty == false else { return false }
        if SearchScoring.probableMatch(query: query, searchableMask: titleMask, sensitivity: sensitivity),
           SearchScoring.matchPrepared(
               query: query,
               normalizedTitle: normalizedTitle,
               normalizedSubtitle: nil,
               normalizedKeywords: [],
               normalizedAliases: [],
               sensitivity: sensitivity
           ) != nil {
            return true
        }
        if SearchScoring.probableMatch(query: query, searchableMask: urlMask, sensitivity: sensitivity),
           SearchScoring.matchPrepared(
               query: query,
               normalizedTitle: "",
               normalizedSubtitle: normalizedURL,
               normalizedKeywords: [],
               normalizedAliases: [],
               sensitivity: sensitivity
           ) != nil {
            return true
        }
        switch kind {
        case .history:
            let mask = urlMask | Self.historyMask
            guard SearchScoring.probableMatch(query: query, searchableMask: mask, sensitivity: sensitivity),
                  Self.mayMatchHistoryPrefix(query) else { return false }
            return SearchScoring.matchPrepared(
                query: query,
                normalizedTitle: "",
                normalizedSubtitle: "history \(normalizedURL)",
                normalizedKeywords: [],
                normalizedAliases: [],
                sensitivity: sensitivity
            ) != nil
        case .bookmark:
            let mask = Self.bookmarkMask | browser.displayNameMask
            guard SearchScoring.probableMatch(query: query, searchableMask: mask, sensitivity: sensitivity) else {
                return false
            }
            return SearchScoring.matchPrepared(
                query: query,
                normalizedTitle: "",
                normalizedSubtitle: "bookmark \(browser.normalizedDisplayName)",
                normalizedKeywords: [],
                normalizedAliases: [],
                sensitivity: sensitivity
            ) != nil
        case .tab:
            let mask = Self.openTabMask | browser.displayNameMask
            guard SearchScoring.probableMatch(query: query, searchableMask: mask, sensitivity: sensitivity) else {
                return false
            }
            return SearchScoring.matchPrepared(
                query: query,
                normalizedTitle: "",
                normalizedSubtitle: "open tab \(browser.normalizedDisplayName)",
                normalizedKeywords: [],
                normalizedAliases: [],
                sensitivity: sensitivity
            ) != nil
        }
    }

    private static func normalizeAndMask(_ value: String) -> (String, UInt64) {
        let utf8 = value.utf8
        for byte in utf8 where byte == 0 || byte >= 128 {
            let normalized = SearchScoring.normalize(value)
            return (normalized, SearchScoring.characterMask(normalized))
        }
        var output: [UInt8] = []
        output.reserveCapacity(utf8.count)
        var mask: UInt64 = 0
        var needsSeparator = false
        for byte in utf8 {
            let lowered: UInt8
            if byte >= 65 && byte <= 90 {
                lowered = byte | 0x20
                mask |= 1 &<< UInt64(lowered - 97)
            } else if byte >= 97 && byte <= 122 {
                lowered = byte
                mask |= 1 &<< UInt64(lowered - 97)
            } else if byte >= 48 && byte <= 57 {
                lowered = byte
                mask |= 1 &<< UInt64(lowered - 48 + 26)
            } else {
                if output.isEmpty == false { needsSeparator = true }
                continue
            }
            if needsSeparator {
                output.append(32)
                mask |= 1 &<< 63
                needsSeparator = false
            }
            output.append(lowered)
        }
        return (String(decoding: output, as: UTF8.self), mask)
    }

    private static func mayMatchHistoryPrefix(_ query: SearchScoring.PreparedQuery) -> Bool {
        if query.tokenCount > 1 {
            return query.tokenMasks.contains { ($0 & ~historyMask).nonzeroBitCount <= 2 }
        }
        let normalized = query.normalized
        if normalized.hasPrefix("h") || "history".contains(normalized) { return true }
        return normalized.count >= 5 && (query.tokenMasks[0] & ~historyMask).nonzeroBitCount <= 2
    }
}

struct LiveTab: Decodable {
    let title: String
    let url: String

    private enum CodingKeys: String, CodingKey { case title, url }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        url = (try? container.decodeIfPresent(String.self, forKey: .url)) ?? ""
    }
}
struct FirefoxLiveTabs: Decodable {
    let tabs: [LiveTab]
}
struct ParsedBookmark: Sendable { let title: String; let url: String }

struct FirefoxSessionTab: Sendable {
    let title: String
    let url: String
}

struct FirefoxSession: Sendable {
    let tabs: [FirefoxSessionTab]
}

enum FirefoxSessionParser {
    private static let header = Data([0x6d, 0x6f, 0x7a, 0x4c, 0x7a, 0x34, 0x30, 0x00])
    private static let maximumDecodedSize = 32 * 1024 * 1024

    static func isAllowedDecodedSize(_ size: Int) -> Bool {
        size > 0 && size <= maximumDecodedSize
    }

    static func parse(_ data: Data) -> FirefoxSession? {
        guard let json = decode(data),
              let root = (BestEffort.attempt("browser session JSON") { try JSONSerialization.jsonObject(with: json) }) as? [String: Any],
              let windows = root["windows"] as? [[String: Any]] else { return nil }

        let tabs = windows.flatMap { window in
            (window["tabs"] as? [[String: Any]] ?? []).compactMap { tab -> FirefoxSessionTab? in
                guard let entries = tab["entries"] as? [[String: Any]], entries.isEmpty == false else { return nil }
                let rawIndex = tab["index"] as? Int ?? entries.count
                let index = min(max(rawIndex - 1, 0), entries.count - 1)
                guard let url = entries[index]["url"] as? String, url.isEmpty == false else { return nil }
                return FirefoxSessionTab(title: entries[index]["title"] as? String ?? "", url: url)
            }
        }
        return FirefoxSession(tabs: tabs)
    }

    private static func decode(_ data: Data) -> Data? {
        guard data.starts(with: header) else { return data }
        let sizeOffset = header.count
        guard data.count >= sizeOffset + 4 else { return nil }
        let size = data[sizeOffset..<(sizeOffset + 4)].enumerated().reduce(UInt32(0)) { result, item in
            result | UInt32(item.element) << UInt32(item.offset * 8)
        }
        guard isAllowedDecodedSize(Int(size)) else { return nil }
        let compressed = Array(data[(sizeOffset + 4)...])
        return decodeLZ4Block(compressed, outputSize: Int(size))
    }

    private static func decodeLZ4Block(_ input: [UInt8], outputSize: Int) -> Data? {
        var output: [UInt8] = []
        output.reserveCapacity(outputSize)
        var inputIndex = 0

        while inputIndex < input.count {
            let token = input[inputIndex]
            inputIndex += 1

            var literalLength = Int(token >> 4)
            if literalLength == 15 {
                guard let length = readExtendedLength(input, index: &inputIndex) else { return nil }
                let (expandedLength, overflow) = literalLength.addingReportingOverflow(length)
                guard overflow == false else { return nil }
                literalLength = expandedLength
            }
            guard literalLength <= outputSize - output.count,
                  literalLength <= input.count - inputIndex else { return nil }
            output.append(contentsOf: input[inputIndex..<(inputIndex + literalLength)])
            inputIndex += literalLength

            if inputIndex == input.count { break }
            guard inputIndex + 2 <= input.count else { return nil }
            let offset = Int(input[inputIndex]) | (Int(input[inputIndex + 1]) << 8)
            inputIndex += 2
            guard offset > 0, offset <= output.count else { return nil }

            var matchLength = Int(token & 0x0f) + 4
            if matchLength - 4 == 15 {
                guard let length = readExtendedLength(input, index: &inputIndex) else { return nil }
                let (expandedLength, overflow) = matchLength.addingReportingOverflow(length)
                guard overflow == false else { return nil }
                matchLength = expandedLength
            }
            guard matchLength <= outputSize - output.count else { return nil }
            let matchStart = output.count - offset
            for index in 0..<matchLength {
                output.append(output[matchStart + index])
            }
        }

        guard output.count == outputSize else { return nil }
        return Data(output)
    }

    private static func readExtendedLength(_ input: [UInt8], index: inout Int) -> Int? {
        var length = 0
        while true {
            guard index < input.count else { return nil }
            let value = Int(input[index])
            index += 1
            let (nextLength, overflow) = length.addingReportingOverflow(value)
            guard overflow == false else { return nil }
            length = nextLength
            if value != 255 { return length }
        }
    }
}

enum ChromeBookmarkParser {
    static func parse(_ object: Any) -> [ParsedBookmark] {
        guard let root = object as? [String: Any] else { return [] }
        if let roots = root["roots"] as? [String: Any] {
            return parseRoots(roots)
        }
        let direct = parseNode(root)
        if direct.isEmpty == false { return direct }
        return parseRoots(root)
    }

    private static func parseRoots(_ roots: [String: Any]) -> [ParsedBookmark] {
        let preferred = ["bookmark_bar", "other", "synced"]
        let orderedKeys = preferred.filter { roots[$0] != nil }
            + roots.keys.filter { preferred.contains($0) == false }.sorted()
        return orderedKeys.flatMap { key in
            roots[key].map(parseNode) ?? []
        }
    }

    private static func parseNode(_ object: Any) -> [ParsedBookmark] {
        guard let node = object as? [String: Any] else { return [] }
        var results: [ParsedBookmark] = []
        if node["type"] as? String == "url", let url = node["url"] as? String {
            results.append(ParsedBookmark(title: node["name"] as? String ?? "", url: url))
        }
        if let children = node["children"] as? [Any] {
            results += children.flatMap(parseNode)
        }
        return results
    }
}

enum SafariBookmarkParser {
    static func parse(_ object: NSDictionary) -> [ParsedBookmark] { parseNode(object) }

    private static func parseNode(_ object: NSDictionary) -> [ParsedBookmark] {
        var results: [ParsedBookmark] = []
        if object["WebBookmarkType"] as? String == "WebBookmarkTypeLeaf",
           let url = object["URLString"] as? String {
            let title = object["URIDictionary"] is NSDictionary
                ? ((object["URIDictionary"] as? NSDictionary)?["title"] as? String ?? "")
                : ""
            results.append(ParsedBookmark(title: title, url: url))
        }
        if let children = object["Children"] as? [NSDictionary] { results += children.flatMap(parseNode) }
        return results
    }
}

private enum LocalSQLite {
    enum StepOutcome<Value> {
        case success(Value)
        case busyOrLocked
        case failed
    }

    private static let busyTimeoutMilliseconds: Int32 = 100
    private static let sidecarSuffixes = ["-wal", "-shm", "-journal"]
    private static let retryableCodes: Set<Int32> = [
        SQLITE_BUSY,
        SQLITE_LOCKED,
        SQLITE_CANTOPEN,
        SQLITE_READONLY,
        SQLITE_IOERR,
        SQLITE_PROTOCOL,
        SQLITE_PERM
    ]

    static func isRetryable(_ code: Int32) -> Bool {
        retryableCodes.contains(code & 0xFF)
    }

    static func readOnlyURI(for database: URL) -> String {
        var escaped = ""
        escaped.reserveCapacity(database.path.utf8.count + 16)
        for scalar in database.path.unicodeScalars {
            switch scalar {
            case "%": escaped.append("%25")
            case "?": escaped.append("%3F")
            case "#": escaped.append("%23")
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "file:\(escaped)?mode=ro"
    }

    static func withDatabase<Value>(
        at database: URL,
        _ body: (OpaquePointer) -> StepOutcome<Value>
    ) -> Value? {
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }

        let directResult = openAndRun(
            path: readOnlyURI(for: database),
            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
            body: body
        )
        switch directResult {
        case .success(let value):
            return value
        case .failed:
            return nil
        case .busyOrLocked:
            return withTemporaryCopy(of: database, body: body)
        }
    }

    static func queryRows<Row>(
        db: OpaquePointer,
        sql: String,
        limit: Int? = nil,
        readRow: (OpaquePointer, inout Bool) -> Row?
    ) -> StepOutcome<[Row]> {
        var statement: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepareRC == SQLITE_OK, let statement else {
            return isRetryable(prepareRC) ? .busyOrLocked : .failed
        }
        defer { sqlite3_finalize(statement) }

        var rows: [Row] = []
        if let limit { rows.reserveCapacity(min(limit, 2000)) }
        while true {
            let stepRC = sqlite3_step(statement)
            if stepRC == SQLITE_ROW {
                var stop = false
                if let row = readRow(statement, &stop) {
                    rows.append(row)
                }
                if stop { return .success(rows) }
                if let limit, rows.count >= limit { return .success(rows) }
            } else if stepRC == SQLITE_DONE {
                return .success(rows)
            } else {
                return isRetryable(stepRC) ? .busyOrLocked : .failed
            }
        }
    }

    static func columnText(_ statement: OpaquePointer?, index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        let length = Int(sqlite3_column_bytes(statement, index))
        guard length > 0 else { return "" }
        return String(
            decoding: UnsafeBufferPointer(start: pointer, count: length),
            as: UTF8.self
        )
    }

    private static func openAndRun<Value>(
        path: String,
        flags: Int32,
        body: (OpaquePointer) -> StepOutcome<Value>
    ) -> StepOutcome<Value> {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(path, &handle, flags, nil)
        defer {
            if let handle { sqlite3_close(handle) }
        }
        guard openRC == SQLITE_OK, let db = handle else {
            return isRetryable(openRC) ? .busyOrLocked : .failed
        }
        sqlite3_busy_timeout(db, busyTimeoutMilliseconds)
        return body(db)
    }

    private static func withTemporaryCopy<Value>(
        of database: URL,
        body: (OpaquePointer) -> StepOutcome<Value>
    ) -> Value? {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("foundry-browser-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        guard (BestEffort.attempt("create sqlite snapshot dir") {
            try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        }) != nil else { return nil }

        let tempDB = tempDir.appendingPathComponent(database.lastPathComponent)
        guard (BestEffort.attempt("snapshot \(database.lastPathComponent)") {
            try fileManager.copyItem(at: database, to: tempDB)
        }) != nil else { return nil }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempDB.path)

        for suffix in sidecarSuffixes {
            let source = URL(fileURLWithPath: database.path + suffix)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let destination = URL(fileURLWithPath: tempDB.path + suffix)
            BestEffort.attempt("copy sqlite sidecar \(source.lastPathComponent)") {
                try fileManager.copyItem(at: source, to: destination)
            }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }

        let writableOutcome = openAndRun(
            path: tempDB.path,
            flags: SQLITE_OPEN_READWRITE,
            body: body
        )
        if case .success(let value) = writableOutcome {
            return value
        }
        let readOnlyOutcome = openAndRun(
            path: readOnlyURI(for: tempDB),
            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
            body: body
        )
        if case .success(let value) = readOnlyOutcome {
            return value
        }
        return nil
    }
}
