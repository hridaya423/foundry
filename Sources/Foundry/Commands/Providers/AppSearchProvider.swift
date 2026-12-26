import AppKit
import Foundation
import FoundryDomain
import FoundryServices
import os

final class AppSearchProvider: CommandProvider, Sendable {
    let id = "foundry.apps"

    private let appCache: InstalledAppCache

    init(diagnostics: DiagnosticsService, roots: [URL]? = nil, extraApps: [URL]? = nil, index: (any AppIndexing)? = nil) {
        let useLiveIndex = roots == nil && index == nil
        self.appCache = InstalledAppCache(roots: roots ?? Self.appSearchRoots(), extraApps: extraApps ?? (roots == nil ? Self.coreServicesApps : []),
            index: index ?? (useLiveIndex ? LiveAppIndex() : nil), diagnostics: diagnostics)
    }

    static let coreServicesApps: [URL] = [
        "Finder", "Applications/Keychain Access", "Applications/Archive Utility", "Applications/Directory Utility",
        "Applications/Feedback Assistant", "Applications/Ticket Viewer", "Applications/Wireless Diagnostics"
    ].map { URL(fileURLWithPath: "/System/Library/CoreServices/\($0).app") }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let normalizedQuery = SearchScoring.PreparedQuery(query: request.query)
        guard normalizedQuery.normalized.isEmpty == false else { return [] }

        let running = runningBundleIDs()
        let apps = await appCache.current()
        return await Self.scan(apps: apps, query: normalizedQuery, request: request, running: running)
    }

    /// Scores the catalog against the prepared query. Large catalogs are split
    /// into fixed chunks scored on cooperative-pool threads in parallel and
    /// reassembled in catalog order, so results stay deterministic.
    private static func scan(
        apps: [InstalledApp],
        query normalizedQuery: SearchScoring.PreparedQuery,
        request: CommandSearchRequest,
        running: Set<String>
    ) async -> [CommandResult] {
        func match(_ app: InstalledApp) -> CommandResult? {
            let resultID = "app.\(app.identity)"
            let aliases = request.customAliases[resultID] ?? []
            guard SearchScoring.matches(normalizedQuery, searchableMask: app.searchableMask, normalizedTitle: app.normalizedName,
                normalizedSubtitle: nil, normalizedKeywords: app.scanKeywords, normalizedAliases: [], customAliases: aliases,
                sensitivity: request.sensitivity) else { return nil }
            return result(for: app, isRunning: running.contains(app.bundleIdentifier), searchAliases: aliases,
                searchKeywords: app.normalizedSearchCandidates)
        }

        guard apps.count >= 96 else {
            return apps.compactMap { app in Task.isCancelled ? nil : match(app) }
        }

        let chunkCount = min(4, (apps.count + 63) / 64)
        let chunkSize = (apps.count + chunkCount - 1) / chunkCount
        let chunks = await withTaskGroup(of: (index: Int, results: [CommandResult]).self) { group in
            for chunkIndex in 0..<chunkCount {
                let slice = apps[(chunkIndex * chunkSize)..<min(apps.count, (chunkIndex + 1) * chunkSize)]
                group.addTask { (chunkIndex, slice.compactMap(match)) }
            }
            var chunks: [(index: Int, results: [CommandResult])] = []
            for await chunk in group { chunks.append(chunk) }
            return chunks.sorted { $0.index < $1.index }
        }
        return chunks.flatMap(\.results)
    }

    private func runningBundleIDs() -> Set<String> {
        RunningAppsSnapshot.bundleIDs()
    }

    func defaultResults() async -> [CommandResult] {
        let running = runningBundleIDs()
        return await appCache.current().map { app in
            Self.result(for: app, isRunning: running.contains(app.bundleIdentifier), searchAliases: [], searchKeywords: app.normalizedSearchCandidates)
        }
    }

    static func actions(identity: String, name: String, path: String, bundleID: String, isRunning: Bool) -> [CommandAction] {
        var actions: [CommandAction] = []
        if isRunning, bundleID.isEmpty == false {
            actions += [
                CommandAction(id: "app.\(identity).quit", title: "Quit", behavior: QuitApplicationAction(bundleID: bundleID, name: name)),
                CommandAction(id: "app.\(identity).hide", title: "Hide", behavior: HideApplicationAction(bundleID: bundleID, name: name)),
                CommandAction(id: "app.\(identity).force-quit", title: "Force Quit", behavior: ForceQuitApplicationAction(bundleID: bundleID, name: name))
            ]
        }
        actions += [
            CommandAction(id: "app.\(identity).reveal", title: "Show in Finder", behavior: RevealFileAction(path: path)),
            CommandAction(id: "app.\(identity).copy-path", title: "Copy Path", behavior: CopyToClipboardAction(path))
        ]
        if bundleID.isEmpty == false {
            actions.append(CommandAction(id: "app.\(identity).copy-bundle-id", title: "Copy Bundle ID", behavior: CopyToClipboardAction(bundleID)))
        }
        return actions
    }

    private static func result(for app: InstalledApp, isRunning: Bool, searchAliases: [String]? = nil, searchKeywords: [String]? = nil) -> CommandResult {
        let path = app.path.path
        return CommandResult(
            id: "app.\(app.identity)",
            title: app.name,
            subtitle: nil,
            icon: CommandIcon(fallback: app.fallbackIcon, filePath: path),
            searchAliases: (searchAliases ?? []) + app.normalizedSearchCandidates,
            searchKeywords: searchKeywords ?? [],
            payload: .app(identity: app.identity),
            primaryAction: CommandAction(id: "app.\(app.identity).open", title: "Open", behavior: OpenAppAction(path: path, name: app.name)),
            secondaryActions: actions(identity: app.identity, name: app.name, path: path, bundleID: app.bundleIdentifier, isRunning: isRunning)
        )
    }

    fileprivate static func loadApps(roots: [URL], extraApps: [URL] = [], diagnostics: DiagnosticsService) -> [InstalledApp] {
        let span = diagnostics.startSpan("apps.load")
        defer { diagnostics.endSpan(span) }

        var seen = Set<String>()
        var discovered: [InstalledApp] = []

        for root in roots where FileManager.default.fileExists(atPath: root.path) {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            while let url = autoreleasepool(invoking: { enumerator.nextObject() as? URL }) {
                guard url.pathExtension == "app" else { continue }
                enumerator.skipDescendants()

                guard let app = InstalledApp(url: url) else { continue }
                guard seen.insert(app.identity).inserted else { continue }
                discovered.append(app)
            }
        }

        for url in extraApps {
            guard let app = InstalledApp(url: url), seen.insert(app.identity).inserted else { continue }
            discovered.append(app)
        }

        diagnostics.log("Loaded \(discovered.count) installed apps")
        return discovered.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func appSearchRoots() -> [URL] {
        var roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications")
        ]

        roots.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"))
        return roots
    }
}

private final class InstalledAppCache: Sendable {
    private struct State {
        var apps: [InstalledApp] = []
        var rootSignature: [AppRootSignature] = []
        var hasLoaded = false
        var refreshTask: Task<[InstalledApp], Never>?
        var refreshGeneration = 0
        var nextRefresh = Date.distantPast
        var nextSignatureCheck = Date.distantPast
        /// Live index pushed changes after the last reload began — the next read waits for a reload.
        var invalidated = false
        var updateGeneration = 0
    }

    private let roots: [URL]
    private let extraApps: [URL]
    private let index: (any AppIndexing)?
    private let diagnostics: DiagnosticsService
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let refreshInterval: TimeInterval = 30
    private let signatureCheckInterval: TimeInterval

    init(roots: [URL], extraApps: [URL], index: (any AppIndexing)?, diagnostics: DiagnosticsService) {
        self.roots = roots
        self.extraApps = extraApps
        self.index = index
        self.diagnostics = diagnostics
        self.signatureCheckInterval = index == nil ? 0 : 1.0
        index?.onUpdate = { [weak self] in
            self?.state.withLock {
                $0.nextRefresh = .distantPast
                $0.invalidated = true
                $0.updateGeneration += 1
            }
            _ = self?.loadTask()
        }
    }

    func current() async -> [InstalledApp] {
        index?.start()
        let now = Date()

        let (cached, stale, needsSignatureCheck): ([InstalledApp]?, Bool, Bool) = state.withLock { state in
            guard state.hasLoaded else { return (nil, false, false) }
            let isStale = now >= state.nextRefresh || state.invalidated
            let shouldCheckSignature = signatureCheckInterval <= 0 || now >= state.nextSignatureCheck
            return (state.apps, isStale, shouldCheckSignature)
        }
        if let cached {
            if needsSignatureCheck {
                let signature = rootSignatures()
                let signatureMatches = state.withLock { state -> Bool in
                    state.nextSignatureCheck = now.addingTimeInterval(signatureCheckInterval)
                    return signature == state.rootSignature
                }
                if signatureMatches == false {
                    return await finishRefresh(loadTask().value)
                }
            }
            if stale {
                let task = loadTask()
                // Index-driven invalidation awaits the reload; the periodic
                // rescan stays stale-while-revalidate to keep search snappy.
                if state.withLock({ $0.invalidated }) {
                    return await finishRefresh(task.value)
                }
                Task { [weak self] in
                    self?.finishRefresh(await task.value)
                }
            }
            return cached
        }

        return await finishRefresh(loadTask().value)
    }

    private func loadTask() -> Task<[InstalledApp], Never> {
        state.withLock { state in
            if let refreshTask = state.refreshTask {
                return refreshTask
            }
            let extraApps = self.extraApps + (self.index?.urls ?? [])
            let task = Task.detached(priority: .utility) {
                AppSearchProvider.loadApps(roots: self.roots, extraApps: extraApps, diagnostics: self.diagnostics)
            }
            state.refreshTask = task
            state.refreshGeneration = state.updateGeneration
            return task
        }
    }

    @discardableResult
    private func finishRefresh(_ discovered: [InstalledApp]) -> [InstalledApp] {
        let signature = rootSignatures()
        let now = Date()
        return state.withLock { state in
            if discovered.isEmpty == false || state.apps.isEmpty {
                state.apps = discovered
            }
            state.rootSignature = signature
            state.hasLoaded = true
            state.invalidated = state.refreshGeneration != state.updateGeneration
            state.nextRefresh = now.addingTimeInterval(refreshInterval)
            state.nextSignatureCheck = now.addingTimeInterval(signatureCheckInterval)
            state.refreshTask = nil
            return state.apps
        }
    }

    private func rootSignatures() -> [AppRootSignature] {
        roots.map { root in
            var info = stat()
            guard stat(root.path, &info) == 0 else {
                return AppRootSignature(exists: false, mtimeSec: 0, mtimeNsec: 0)
            }
            return AppRootSignature(exists: true, mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec)
        }
    }
}

private struct AppRootSignature: Equatable {
    let exists: Bool
    let mtimeSec: Int
    let mtimeNsec: Int
}

private struct InstalledApp: Sendable {
    let name: String
    let bundleIdentifier: String
    let path: URL
    let normalizedName: String
    let normalizedSearchCandidates: [String]
    let scanKeywords: [String]
    let searchableMask: UInt64

    var identity: String {
        if bundleIdentifier.isEmpty == false { return bundleIdentifier }
        return path.path.replacingOccurrences(of: "/", with: ".")
    }

    var fallbackIcon: String {
        let words = name.split(separator: " ")
        let initials = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        return initials.isEmpty ? "AP" : initials
    }

    init?(url: URL) {
        let metadata: (displayName: String?, bundleName: String?, bundleIdentifier: String)? = autoreleasepool {
            let plistURL = url.appendingPathComponent("Contents/Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let info = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                return (
                    info["CFBundleDisplayName"] as? String,
                    info["CFBundleName"] as? String,
                    info["CFBundleIdentifier"] as? String ?? ""
                )
            }
            guard let bundle = Bundle(url: url) else { return nil }
            let info = bundle.infoDictionary ?? [:]
            return (
                info["CFBundleDisplayName"] as? String,
                info["CFBundleName"] as? String,
                bundle.bundleIdentifier ?? ""
            )
        }
        guard let metadata else { return nil }

        let fileName = url.deletingPathExtension().lastPathComponent
        let resolvedName = metadata.displayName ?? metadata.bundleName ?? fileName

        self.name = resolvedName
        self.bundleIdentifier = metadata.bundleIdentifier
        self.path = url
        let title = SearchScoring.normalize(resolvedName)
        self.normalizedName = title
        self.normalizedSearchCandidates = [
            resolvedName,
            metadata.bundleIdentifier,
            fileName
        ]
        .map(SearchScoring.normalize)
        .filter { $0.isEmpty == false }
        self.scanKeywords = normalizedSearchCandidates.filter { $0 != title }
        self.searchableMask = self.normalizedSearchCandidates.reduce(0) { $0 | SearchScoring.characterMask($1) }
    }
}
