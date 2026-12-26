import AppKit
import Darwin
import Foundation
import FoundryDomain
import FoundryServices
import os

struct FileSearchConfig: Codable, Equatable, Sendable {
    static let defaultExcluded = ["Library", "node_modules", ".git", ".Trash", "DerivedData", ".build"]
    static let `default` = FileSearchConfig(folders: ["~"], excludedFolders: defaultExcluded)

    var folders: [String]
    var excludedFolders: [String]

    init(folders: [String], excludedFolders: [String] = defaultExcluded) {
        self.folders = folders
        self.excludedFolders = excludedFolders
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
        self.folders = folders.isEmpty ? Self.default.folders : folders
        excludedFolders = try container.decodeIfPresent([String].self, forKey: .excludedFolders) ?? Self.defaultExcluded
    }

    var scopes: [URL] { folders.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }
}

final class FileSearchProvider: CommandProvider, Sendable {
    let id = "foundry.files"
    var searchPolicy: CommandProviderSearchPolicy { CommandProviderSearchPolicy(tier: .deferred) }
    var searchTimeout: Duration? { .milliseconds(3_500) }

    static let prefix = "f "
    static let resultLimit = 12
    static let streamLimit = 200
    static let rawStreamLimit = 2_000
    static let commandID = "foundry.files.search"

    static let kindPredicates: [String: String] = [
        "pdf": "kMDItemContentType == 'com.adobe.pdf'",
        "image": "kMDItemContentTypeTree == 'public.image'",
        "photo": "kMDItemContentTypeTree == 'public.image'",
        "folder": "kMDItemContentType == 'public.folder'",
        "doc": "(kMDItemContentTypeTree == 'public.text' || kMDItemContentType == 'com.adobe.pdf' || kMDItemContentTypeTree == " +
            "'public.presentation' || kMDItemContentTypeTree == 'public.spreadsheet')",
        "document": "(kMDItemContentTypeTree == 'public.text' || kMDItemContentType == 'com.adobe.pdf' || kMDItemContentTypeTree == " +
            "'public.presentation' || kMDItemContentTypeTree == 'public.spreadsheet')",
        "code": "kMDItemContentTypeTree == 'public.source-code'",
        "audio": "kMDItemContentTypeTree == 'public.audio'",
        "music": "kMDItemContentTypeTree == 'public.audio'",
        "video": "kMDItemContentTypeTree == 'public.movie'",
        "movie": "kMDItemContentTypeTree == 'public.movie'",
        "archive": "kMDItemContentTypeTree == 'public.archive'",
        "app": "kMDItemContentType == 'com.apple.application-bundle'",
        "application": "kMDItemContentType == 'com.apple.application-bundle'",
        "text": "kMDItemContentTypeTree == 'public.text'"
    ]

    private let settings: @Sendable () -> FileSearchConfig
    private let find: @Sendable (_ predicate: String, _ scope: URL, _ excluded: Set<String>) async throws -> [String]
    private let spotlightProbe = SpotlightProbe()

    init(settings: @escaping @Sendable () -> FileSearchConfig = { .default }) {
        self.settings = settings
        self.find = FileSearchProvider.spotlight
    }

    init(settings: @escaping @Sendable () -> FileSearchConfig = { .default }, find: @escaping @Sendable (String, URL) async throws -> [String]) {
        self.settings = settings
        self.find = { predicate, scope, _ in try await find(predicate, scope) }
    }

    convenience init(scope: URL, find: @escaping @Sendable (String, URL) async throws -> [String]) {
        self.init(settings: { FileSearchConfig(folders: [scope.path]) }, find: find)
    }

    func isActive(for query: String) -> Bool {
        Self.isFileQuery(query) || Self.matchesCommand(query)
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        guard let query = Self.fileQuery(request.query) else {
            return Self.matchesCommand(request.query) ? [Self.searchFilesCommand] : []
        }
        let parsed = Self.parse(query)
        guard parsed.term.isEmpty || parsed.term.count >= 2 || parsed.kinds.isEmpty == false else { return [] }
        let config = settings()
        var seenScopes = Set<String>()
        let scopes = config.scopes.filter { seenScopes.insert($0.path).inserted }
        let excluded = Set(config.excludedFolders)
        let predicate = Self.predicate(for: parsed)
        var usable: [String] = []
        do {
            usable = try await withThrowingTaskGroup(of: [String].self) { group in
                for scope in scopes {
                    group.addTask { Self.filter(try await self.find(predicate, scope, excluded), scope: scope, excluded: excluded) }
                }
                var seen = Set<String>()
                var merged: [String] = []
                for try await paths in group { merged += paths.filter { seen.insert($0).inserted } }
                return merged
            }
        } catch FileSearchError.spotlightDisabled {
            return [Self.spotlightDisabledResult]
        } catch {
            return []
        }
        guard Task.isCancelled == false else { return [] }
        // NSMetadataQuery can't tell "no matches" from "indexing off" —
        // probe once per launch only when a search comes back empty.
        if usable.isEmpty, let first = scopes.first, await spotlightProbe.isDisabled(scope: first) {
            return [Self.spotlightDisabledResult]
        }
        let ranked = parsed.term.isEmpty ? Self.recent(usable) : Self.rank(usable, term: parsed.term)
        return ranked.map(Self.result)
    }

    func defaultResults() async -> [CommandResult] { [Self.searchFilesCommand] }

    func fallbackResults(matching query: String, sensitivity _: SearchSensitivity) async -> [CommandResult] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.count >= 2, !Self.isFileQuery(query) else { return [] }
        return [CommandResult(
            id: Self.commandID,
            title: "Search Files for \u{201C}\(term)\u{201D}",
            subtitle: "Spotlight, in your home folder",
            icon: Self.searchFilesCommand.icon,
            payload: .command,
            primaryAction: CommandAction(id: "\(Self.commandID).fill", title: "Search Files", behavior: FillQueryAction(Self.prefix + term)),
            secondaryActions: []
        )]
    }

    static func isFileQuery(_ query: String) -> Bool {
        query.prefix(prefix.count).lowercased() == prefix
    }

    static func fileQuery(_ query: String) -> String? {
        guard isFileQuery(query) else { return nil }
        return query.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines).filter { "'\"\\*".contains($0) == false }
    }

    static func matchesCommand(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        return query.count >= 2 && ["search files", "files", "find file"].contains { $0.hasPrefix(query) }
    }

    static let searchFilesCommand = CommandResult(
        id: commandID,
        title: "Search Files",
        subtitle: "Type f and a file name — filter with kind:folder, kind:image, kind:doc, kind:code",
        icon: CommandIcon(fallback: "FI", systemName: "doc.text.magnifyingglass"),
        payload: .command,
        primaryAction: CommandAction(id: "\(commandID).fill", title: "Search Files", behavior: FillQueryAction(prefix)),
        secondaryActions: []
    )

    static func parse(_ query: String) -> (term: String, kinds: [String]) {
        var terms: [String] = []
        var kinds: [String] = []
        for token in query.split(separator: " ") {
            let lower = token.lowercased()
            if lower.hasPrefix("kind:") {
                if kindPredicates[String(lower.dropFirst(5))] != nil {
                    kinds.append(String(lower.dropFirst(5)))
                }
                continue
            }
            terms.append(String(token))
        }
        return (terms.joined(separator: " "), kinds)
    }

    static func predicate(for parsed: (term: String, kinds: [String])) -> String {
        var parts: [String] = []
        if parsed.term.isEmpty {
            parts.append("kMDItemContentChangeDate >= $time.this_week")
        } else {
            parts.append("kMDItemFSName == '*\(parsed.term)*'cd")
        }
        parts += parsed.kinds.compactMap { kindPredicates[$0] }
        return parts.joined(separator: " && ")
    }

    static func recent(_ paths: [String]) -> [String] {
        guard paths.isEmpty == false, resultLimit > 0 else { return [] }
        var top: [(path: String, sec: Int, nsec: Int)] = []
        top.reserveCapacity(min(paths.count, resultLimit))
        for path in paths {
            let mtime = modificationTimestamp(atPath: path)
            if top.count == resultLimit {
                let last = top[resultLimit - 1]
                guard isNewer(mtime, than: (last.sec, last.nsec)) else { continue }
            }
            let insertion = top.firstIndex { isNewer(mtime, than: ($0.sec, $0.nsec)) } ?? top.endIndex
            top.insert((path, mtime.sec, mtime.nsec), at: insertion)
            if top.count > resultLimit { top.removeLast() }
        }
        return top.map(\.path)
    }

    /// Spotlight returns index order, which is meaningless to the user —
    /// score each path's basename against the term and take the best.
    static func rank(_ paths: [String], term: String) -> [String] {
        guard paths.isEmpty == false, resultLimit > 0 else { return [] }
        let query = SearchScoring.PreparedQuery(query: term)
        let hasQuery = query.normalized.isEmpty == false
        var topPositive: [(path: String, score: Double)] = []
        topPositive.reserveCapacity(min(paths.count, resultLimit))
        var topZero: [String] = []
        topZero.reserveCapacity(min(paths.count, resultLimit))

        for path in paths {
            let score = hasQuery ? basenameScore(for: path, query: query) : 0
            if score > 0 {
                let candidate = (path, score)
                if topPositive.count == resultLimit {
                    guard ranksBefore(candidate, topPositive[resultLimit - 1]) else { continue }
                }
                let insertion = topPositive.firstIndex { ranksBefore(candidate, $0) } ?? topPositive.endIndex
                topPositive.insert(candidate, at: insertion)
                if topPositive.count > resultLimit {
                    topPositive.removeLast()
                } else {
                    let neededZero = resultLimit - topPositive.count
                    if neededZero == 0 {
                        topZero.removeAll(keepingCapacity: false)
                    } else if topZero.count > neededZero {
                        topZero.removeSubrange(neededZero...)
                    }
                }
            } else if topPositive.count < resultLimit {
                let zeroLimit = resultLimit - topPositive.count
                if topZero.count == zeroLimit {
                    guard path.localizedCaseInsensitiveCompare(topZero[zeroLimit - 1]) == .orderedAscending else { continue }
                }
                let insertion = topZero.firstIndex { path.localizedCaseInsensitiveCompare($0) == .orderedAscending } ?? topZero.endIndex
                topZero.insert(path, at: insertion)
                if topZero.count > zeroLimit { topZero.removeLast() }
            }
        }

        if topPositive.count == resultLimit { return topPositive.map(\.path) }
        var ranked = topPositive.map(\.path)
        ranked.append(contentsOf: topZero.prefix(resultLimit - ranked.count))
        return ranked
    }

    static func basename(of path: String) -> String {
        let utf8 = path.utf8
        guard let slice = basenameUTF8(of: utf8) else { return utf8.isEmpty ? "" : "/" }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func basenameUTF8(of utf8: String.UTF8View) -> Substring.UTF8View? {
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let before = utf8.index(before: end)
            if utf8[before] != UInt8(ascii: "/") { break }
            end = before
        }
        guard end > utf8.startIndex else { return nil }
        var start = end
        while start > utf8.startIndex {
            let before = utf8.index(before: start)
            if utf8[before] == UInt8(ascii: "/") { break }
            start = before
        }
        return utf8[start..<end]
    }

    private static func basenameScore(for path: String, query: SearchScoring.PreparedQuery) -> Double {
        let utf8 = path.utf8
        let normalizedTitle: String
        if let slice = basenameUTF8(of: utf8) {
            if let fastResult = normalizeASCII(slice, query: query) {
                guard let title = fastResult else { return 0 }
                normalizedTitle = title
            } else {
                normalizedTitle = SearchScoring.normalize(String(decoding: slice, as: UTF8.self))
            }
        } else {
            normalizedTitle = SearchScoring.normalize(utf8.isEmpty ? "" : "/")
        }
        return SearchScoring.matchPrepared(
            query: query,
            normalizedTitle: normalizedTitle,
            normalizedSubtitle: nil,
            normalizedKeywords: [],
            normalizedAliases: [],
            sensitivity: .high
        )?.score ?? 0
    }

    /// Fast ASCII path matching `SearchScoring.normalize` without Foundation
    /// `CharacterSet` lookups: returns `nil` for non-ASCII/NUL (caller falls
    /// back to `SearchScoring.normalize`), `.some(nil)` when `probableMatch`
    /// rules out the candidate, or `.some(normalized)`.
    private static func normalizeASCII(_ bytes: Substring.UTF8View, query: SearchScoring.PreparedQuery) -> String?? {
        var mask: UInt64 = 0
        for byte in bytes {
            if byte == 0 || byte >= 128 { return nil }
            if byte >= 97 && byte <= 122 {
                mask |= 1 &<< UInt64(byte - 97)
            } else if byte >= 65 && byte <= 90 {
                mask |= 1 &<< UInt64(byte - 65)
            } else if byte >= 48 && byte <= 57 {
                mask |= 1 &<< UInt64(byte - 48 + 26)
            } else {
                mask |= 1 &<< 63
            }
        }
        guard SearchScoring.probableMatch(query: query, searchableMask: mask, sensitivity: .high) else {
            return .some(nil)
        }
        let normalized = String(unsafeUninitializedCapacity: bytes.count) { buffer in
            var count = 0
            var needsSeparator = false
            for byte in bytes {
                let lower: UInt8
                if byte >= 97 && byte <= 122 {
                    lower = byte
                } else if byte >= 65 && byte <= 90 {
                    lower = byte + 32
                } else if byte >= 48 && byte <= 57 {
                    lower = byte
                } else {
                    if count > 0 { needsSeparator = true }
                    continue
                }
                if needsSeparator {
                    buffer[count] = UInt8(ascii: " ")
                    count += 1
                    needsSeparator = false
                }
                buffer[count] = lower
                count += 1
            }
            return count
        }
        return .some(normalized)
    }

    private static func ranksBefore(_ lhs: (path: String, score: Double), _ rhs: (path: String, score: Double)) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        return lhs.path.localizedCaseInsensitiveCompare(rhs.path) == .orderedAscending
    }

    private static func modificationTimestamp(atPath path: String) -> (sec: Int, nsec: Int) {
        var info = Darwin.stat()
        let status = path.withCString { lstat($0, &info) }
        guard status == 0 else { return (.min, 0) }
        return (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
    }

    private static func isNewer(_ lhs: (sec: Int, nsec: Int), than rhs: (sec: Int, nsec: Int)) -> Bool {
        lhs.sec != rhs.sec ? lhs.sec > rhs.sec : lhs.nsec > rhs.nsec
    }

    static func filter(_ paths: [String], scope: URL, excluded: Set<String> = Set(FileSearchConfig.defaultExcluded)) -> [String] {
        let rootPrefix = scopePrefix(for: scope)
        return paths.filter { isIncluded($0, rootPrefix: rootPrefix, excluded: excluded) }
    }

    static func scopePrefix(for scope: URL) -> String {
        let root = scope.standardizedFileURL.path
        return root.hasSuffix("/") ? root : root + "/"
    }

    static func isIncluded(_ path: String, rootPrefix: String, excluded: Set<String>) -> Bool {
        let pathUTF8 = path.utf8
        let prefixUTF8 = rootPrefix.utf8
        guard pathUTF8.count >= prefixUTF8.count, path.hasPrefix(rootPrefix) else { return false }
        var cursor = pathUTF8.index(pathUTF8.startIndex, offsetBy: prefixUTF8.count)
        let end = pathUTF8.endIndex
        while cursor < end {
            while cursor < end && pathUTF8[cursor] == UInt8(ascii: "/") {
                cursor = pathUTF8.index(after: cursor)
            }
            guard cursor < end else { break }
            let componentStart = cursor
            if pathUTF8[componentStart] == UInt8(ascii: ".") { return false }
            while cursor < end && pathUTF8[cursor] != UInt8(ascii: "/") {
                cursor = pathUTF8.index(after: cursor)
            }
            if excluded.isEmpty == false, excluded.contains(String(decoding: pathUTF8[componentStart..<cursor], as: UTF8.self)) {
                return false
            }
        }
        return true
    }

    struct StreamCollector {
        let rootPrefix: String
        let excluded: Set<String>
        let limit: Int
        let rawLimit: Int
        private(set) var paths: [String] = []
        private var seen: Set<String> = []

        init(scope: URL, excluded: Set<String>, limit: Int = FileSearchProvider.streamLimit, rawLimit: Int = FileSearchProvider.rawStreamLimit) {
            self.rootPrefix = FileSearchProvider.scopePrefix(for: scope)
            self.excluded = excluded
            self.limit = limit
            self.rawLimit = rawLimit
        }

        var isFull: Bool { paths.count >= limit || seen.count >= rawLimit }

        @discardableResult
        mutating func ingest(_ path: String) -> Bool {
            guard seen.insert(path).inserted else { return isFull }
            if FileSearchProvider.isIncluded(path, rootPrefix: rootPrefix, excluded: excluded) {
                paths.append(path)
            }
            return isFull
        }
    }

    static let spotlightDisabledResult = CommandResult(
        id: "foundry.files.spotlight-disabled",
        title: "Spotlight Search Is Off",
        subtitle: "File search needs Spotlight indexing on your home folder",
        icon: CommandIcon(fallback: "FI", systemName: "magnifyingglass"),
        payload: .command,
        primaryAction: CommandAction(id: "foundry.files.spotlight-disabled.open", title: "Open Spotlight Settings",
            behavior: OpenURLAction("x-apple.systempreferences:com.apple.Siri-Settings.extension")),
        secondaryActions: []
    )

    /// In-process Spotlight search — the same index `mdfind` reads, without
    /// spawning a process per keystroke.
    static func spotlight(_ predicate: String, scope: URL) async throws -> [String] {
        try await spotlight(predicate, scope: scope, excluded: Set(FileSearchConfig.defaultExcluded))
    }

    static func spotlight(_ predicate: String, scope: URL, excluded: Set<String>) async throws -> [String] {
        await SpotlightQuery.run(
            predicate: NSPredicate(format: predicate),
            scope: scope,
            excluded: excluded,
            limit: streamLimit,
            rawLimit: rawStreamLimit,
            timeout: .seconds(3)
        )
    }

    static func result(_ path: String) -> CommandResult {
        let url = URL(fileURLWithPath: path)
        let parent = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        let id = "file.\(path)"
        var secondary: [CommandAction] = [
            CommandAction(id: "\(id).reveal", title: "Reveal in Finder", behavior: RevealFileAction(path: path)),
            CommandAction(id: "\(id).copy-file", title: "Copy File", behavior: CopyFileAction(path: path)),
            CommandAction(id: "\(id).copy-path", title: "Copy Path", behavior: CopyToClipboardAction(path)),
        ]
        for app in FileAppResolver.apps(for: url) {
            secondary.append(CommandAction(
                id: "\(id).open-with.\(app.path)",
                title: "Open With \(app.name)",
                behavior: OpenFileWithAppAction(path: path, appPath: app.path)
            ))
        }
        secondary += [
            CommandAction(id: "\(id).shelf", title: "Add to File Shelf", behavior: AddToFileShelfAction(path: path)),
            CommandAction(id: "\(id).convert", title: "Convert…", behavior: OpenFileConverterAction(path: path)),
        ]
        if ConversionGraph.visionReadExts.contains(ConversionGraph.normalizedExtension(of: url)) {
            secondary.append(CommandAction(id: "\(id).ocr", title: "Extract Text", behavior: ExtractTextFromImageAction(path: path)))
            secondary.append(CommandAction(id: "\(id).ocr.preview", title: "Preview Extracted Text", behavior: PreviewExtractedTextAction(path: path)))
        }
        secondary += [
            CommandAction(id: "\(id).compress", title: "Compress", behavior: CompressFileAction(path: path)),
            CommandAction(id: "\(id).share", title: "Share…", behavior: ShareFileAction(path: path)),
            CommandAction(id: "\(id).rename", title: "Rename…", behavior: RenameFileAction(path: path)),
            CommandAction(id: "\(id).trash", title: "Move to Trash", behavior: MoveToTrashAction(path: path)),
        ]
        return CommandResult(
            id: id,
            title: url.lastPathComponent,
            subtitle: parent,
            icon: CommandIcon(fallback: "FI", filePath: path),
            payload: .file(url),
            primaryAction: CommandAction(id: "\(id).open", title: "Open", behavior: OpenURLAction(url.absoluteString)),
            secondaryActions: secondary
        )
    }
}

/// LaunchServices-backed "Open With" listing, cached per file extension —
/// Spotlight can produce dozens of results per keystroke and the lookup is
/// stable for a session.
enum FileAppResolver {
    struct App: Equatable { let name: String; let path: String }

    private static let cache = OSAllocatedUnfairLock(initialState: [String: [App]]())

    static func apps(for url: URL, limit: Int = 4) -> [App] {
        let key = url.pathExtension.lowercased()
        if let cached = cache.withLock({ $0[key] }) { return Array(cached.prefix(limit)) }
        let resolved = NSWorkspace.shared.urlsForApplications(toOpen: url).map {
            App(name: $0.deletingPathExtension().lastPathComponent, path: $0.path)
        }
        cache.withLock { $0[key] = resolved }
        return Array(resolved.prefix(limit))
    }
}

enum FileSearchError: Error {
    case spotlightDisabled
}

/// One-shot NSMetadataQuery bridge: streams result paths as Spotlight
/// gathers them, finishes early at the limit, and cleans up on timeout or
/// cancellation. Lives on the main actor — metadata queries are runloop-based.
@MainActor
private final class SpotlightQuery: NSObject {
    private var query: NSMetadataQuery?
    private var continuation: CheckedContinuation<[String], Never>?
    private var observers: [NSObjectProtocol] = []
    private var timeoutTask: Task<Void, Never>?
    private var collector: FileSearchProvider.StreamCollector?

    static func run(
        predicate: NSPredicate,
        scope: URL,
        excluded: Set<String>,
        limit: Int,
        rawLimit: Int,
        timeout: Duration
    ) async -> [String] {
        await SpotlightQuery().collect(
            predicate: predicate,
            scope: scope,
            excluded: excluded,
            limit: limit,
            rawLimit: rawLimit,
            timeout: timeout
        )
    }

    private func collect(
        predicate: NSPredicate,
        scope: URL,
        excluded: Set<String>,
        limit: Int,
        rawLimit: Int,
        timeout: Duration
    ) async -> [String] {
        let query = NSMetadataQuery()
        query.predicate = predicate
        query.searchScopes = [scope]
        query.notificationBatchingInterval = 0.05
        self.query = query
        self.collector = FileSearchProvider.StreamCollector(scope: scope, excluded: excluded, limit: limit, rawLimit: rawLimit)
        observers = [
            NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidUpdate, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.drain() }
            },
            NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.drain()
                    self?.finish()
                }
            },
        ]
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard Task.isCancelled == false else { return }
                    self?.finish()
                }
                query.start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish() }
        }
    }

    private func drain() {
        guard let query, var collector else { return }
        query.disableUpdates()
        defer {
            self.collector = collector
            query.enableUpdates()
        }
        for index in 0..<query.resultCount {
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            if collector.ingest(path) {
                self.collector = collector
                finish()
                return
            }
        }
    }

    private func finish() {
        guard continuation != nil else { return }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        timeoutTask?.cancel()
        query?.stop()
        query = nil
        let result = collector?.paths ?? []
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// `NSMetadataQuery` silently returns nothing when Spotlight indexing is
/// off, so distinguish "no matches" from "disabled" with a single `mdfind`
/// probe — cached for the life of the provider, run at most once per launch.
private actor SpotlightProbe {
    private var cached: Bool?
    private var inFlight: Task<Bool, Never>?

    func isDisabled(scope: URL) async -> Bool {
        if let cached { return cached }
        if let inFlight { return await inFlight.value }
        let task = Task {
            let result = await BestEffort.attempt("probe spotlight indexing") {
                try await ProcessRunner.run(
                    path: "/usr/bin/mdfind",
                    arguments: ["-onlyin", scope.path, "kMDItemFSName == '*'"],
                    timeout: 3,
                    outputLimit: 64 * 1024
                )
            }
            guard let result, result.succeeded == false else { return false }
            let stderr = result.stderr.lowercased()
            return stderr.contains("disabled") || stderr.contains("indexing")
        }
        inFlight = task
        let value = await task.value
        cached = value
        inFlight = nil
        return value
    }
}
