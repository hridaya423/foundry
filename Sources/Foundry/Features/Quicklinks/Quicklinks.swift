import Foundation
import FoundryDomain
import FoundryServices
import os

struct Quicklink: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var name: String
    var link: String
    var keyword: String = ""
    var openWithBundleID: String?
    var useFavicon: Bool?
    var isEnabled: Bool = true

    var takesArgument: Bool { QuicklinkTemplate.argumentRange(in: link) != nil }

    init(id: String = UUID().uuidString, name: String, link: String, keyword: String = "", openWithBundleID: String? = nil, useFavicon: Bool? = nil,
        isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.link = link
        self.keyword = keyword
        self.openWithBundleID = openWithBundleID
        self.useFavicon = useFavicon
        self.isEnabled = isEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try container.decode(String.self, forKey: .name)
        link = try container.decode(String.self, forKey: .link)
        keyword = try container.decodeIfPresent(String.self, forKey: .keyword) ?? ""
        openWithBundleID = try container.decodeIfPresent(String.self, forKey: .openWithBundleID)
        useFavicon = try container.decodeIfPresent(Bool.self, forKey: .useFavicon)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }
}

enum QuicklinkTemplate {
    private static let argumentRegex = try! NSRegularExpression(pattern: #"\{(?i:argument[^}]*|query)\}"#)
    private static let placeholderRegex = try! NSRegularExpression(pattern: argumentRegex.pattern + #"|\{(?:clipboard|selection|date|time)\}"#)

    static func argumentRange(in link: String) -> Range<String.Index>? {
        guard link.utf8.contains(123) else { return nil } // '{'
        let whole = NSRange(link.startIndex..<link.endIndex, in: link)
        guard let match = argumentRegex.firstMatch(in: link, range: whole) else { return nil }
        return Range(match.range, in: link)
    }

    static func replacingArguments(in link: String, with replacement: String) -> String {
        guard link.utf8.contains(123) else { return link } // '{'
        let whole = NSRange(link.startIndex..<link.endIndex, in: link)
        return argumentRegex.stringByReplacingMatches(
            in: link,
            range: whole,
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement)
        )
    }

    static func expand(_ link: String, argument: String, context: @autoclosure () -> SnippetRenderContext) -> String {
        guard link.utf8.contains(UInt8(ascii: "{")) else { return link }
        let isURL = link.contains("://") || link.hasPrefix("mailto:")
        func value(_ raw: String) -> String {
            guard isURL else { return raw }
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&+=?#/")
            return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
        }
        lazy var snapshot = context()
        var result = ""
        var start = link.startIndex
        let whole = NSRange(link.startIndex..<link.endIndex, in: link)
        for match in placeholderRegex.matches(in: link, range: whole) {
            guard let range = Range(match.range, in: link) else { continue }
            result += link[start..<range.lowerBound]
            switch link[range] {
            case "{clipboard}": result += value(snapshot.clipboard)
            case "{selection}": result += value(snapshot.selection)
            case "{date}", "{time}": result += value(SnippetRenderer.render(String(link[range]), context: snapshot).text)
            default: result += value(argument)
            }
            start = range.upperBound
        }
        result += link[start...]
        return result
    }

    static func target(_ expanded: String) -> String {
        guard expanded.hasPrefix("/") || expanded.hasPrefix("~") else { return expanded }
        return URL(fileURLWithPath: (expanded as NSString).expandingTildeInPath).absoluteString
    }

    static let defaults: [Quicklink] = [
        Quicklink(id: "google", name: "Search Google", link: "https://www.google.com/search?q={argument}", keyword: "g"),
        Quicklink(id: "github", name: "Search GitHub", link: "https://github.com/search?q={argument}", keyword: "gh"),
        Quicklink(id: "youtube", name: "Search YouTube", link: "https://www.youtube.com/results?search_query={argument}", keyword: "yt"),
        Quicklink(id: "maps", name: "Search Maps", link: "maps://?q={argument}", keyword: "maps"),
        Quicklink(id: "translate", name: "Google Translate", link: "https://translate.google.com/?sl=auto&text={argument}", keyword: "gt"),
        Quicklink(id: "search-files", name: "Search Files", link: "foundry://files/{argument}", keyword: "sf"),
        Quicklink(id: "duckduckgo", name: "Search DuckDuckGo", link: "https://duckduckgo.com/?q={argument}", keyword: "ddg", isEnabled: false),
        Quicklink(id: "wikipedia", name: "Search Wikipedia", link: "https://en.wikipedia.org/wiki/Special:Search?search={argument}", keyword: "wiki",
            isEnabled: false)
    ]

    static func importRaycast(_ data: Data) throws -> [Quicklink] {
        struct Exported: Decodable {
            let name: String
            let link: String
            let openWithBundleID: String?
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                name = try container.decode(String.self, forKey: .name)
                link = try container.decode(String.self, forKey: .link)
                if let bundleID = try? container.decode(String.self, forKey: .openWith) {
                    openWithBundleID = bundleID.isEmpty ? nil : bundleID
                } else if let app = try? container.decode([String: String].self, forKey: .openWith) {
                    openWithBundleID = app["bundleIdentifier"].flatMap { $0.isEmpty ? nil : $0 }
                } else {
                    openWithBundleID = nil
                }
            }
            enum CodingKeys: String, CodingKey { case name, link, openWith }
        }
        return try JSONDecoder().decode([Exported].self, from: data).map {
            Quicklink(name: $0.name, link: $0.link, openWithBundleID: $0.openWithBundleID)
        }
    }
}

struct IndexedQuicklink: Sendable {
    let link: Quicklink
    let resultID: String
    let takesArgument: Bool
    let isFileSearch: Bool
    let faviconURL: URL?
    let normalizedName: String
    let normalizedKeyword: String
    let normalizedAliases: [String]
    let lowerKeywordPrefix: String?
    let lowerNamePrefix: String?
    let searchableMask: UInt64

    init(link: Quicklink) {
        self.link = link
        self.resultID = "quicklink.\(link.id)"
        self.takesArgument = link.takesArgument
        self.isFileSearch = link.link.hasPrefix(QuicklinkProvider.fileSearchLinkPrefix)
        self.faviconURL = QuicklinkProvider.faviconURL(for: link.link)
        let normName = SearchScoring.normalize(link.name)
        let normKeyword = link.keyword.isEmpty ? "" : SearchScoring.normalize(link.keyword)
        self.normalizedName = normName
        self.normalizedKeyword = normKeyword
        self.normalizedAliases = normKeyword.isEmpty ? [] : [normKeyword]
        self.lowerKeywordPrefix = link.keyword.isEmpty ? nil : link.keyword.lowercased() + " "
        self.lowerNamePrefix = link.name.isEmpty ? nil : link.name.lowercased() + " "
        var mask = SearchScoring.characterMask(normName)
        if normKeyword.isEmpty == false {
            mask |= SearchScoring.characterMask(normKeyword)
        }
        self.searchableMask = mask
    }
}

final class QuicklinkStore: Sendable {
    static let shared = QuicklinkStore()

    private struct Cache {
        let links: [Quicklink]
        let enabledIndexed: [IndexedQuicklink]
    }

    let url: URL
    private let cached = OSAllocatedUnfairLock<Cache?>(initialState: nil)

    init(url: URL = ConfigService.configURL.deletingLastPathComponent().appendingPathComponent("quicklinks.json")) {
        self.url = url
    }

    func load() -> [Quicklink] {
        loadCache().links
    }

    func loadEnabledIndexed() -> [IndexedQuicklink] {
        loadCache().enabledIndexed
    }

    private func loadCache() -> Cache {
        cached.withLock { cached in
            if let cached { return cached }
            let loaded: [Quicklink]
            if FileManager.default.fileExists(atPath: url.path) {
                if let decoded = BestEffort.attempt("load quicklinks", { try JSONDecoder().decode([Quicklink].self, from: Data(contentsOf: url)) }) {
                    loaded = decoded
                } else {
                    BestEffort.attempt("set aside unreadable quicklinks") { try FileManager.default.setAside(url, label: "corrupt", moving: true) }
                    loaded = QuicklinkTemplate.defaults
                }
            } else {
                loaded = QuicklinkTemplate.defaults
            }
            let entry = Cache(links: loaded, enabledIndexed: loaded.filter(\.isEnabled).map(IndexedQuicklink.init))
            cached = entry
            return entry
        }
    }

    func reload() {
        cached.withLock { $0 = nil }
    }

    func save(_ links: [Quicklink]) throws {
        guard cached.withLock({ $0?.links }) != links else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(links).write(to: url, options: .atomic)
        let entry = Cache(links: links, enabledIndexed: links.filter(\.isEnabled).map(IndexedQuicklink.init))
        cached.withLock { $0 = entry }
    }
}

final class QuicklinkProvider: CommandProvider, Sendable {
    let id = "foundry.quicklinks"
    private let store: QuicklinkStore
    private let context: @Sendable () -> SnippetRenderContext
    private let siteIcons: @Sendable () -> Bool

    init(store: QuicklinkStore = .shared, context: @escaping @Sendable () -> SnippetRenderContext = { .current() },
         siteIcons: @escaping @Sendable () -> Bool = { true }) {
        self.store = store
        self.context = context
        self.siteIcons = siteIcons
    }

    static let createCommand = CommandResult(
        id: "quicklink.create",
        title: "Create Quicklink",
        subtitle: "Name, link with {argument}, keyword — edit in Settings",
        icon: CommandIcon(fallback: "QL", systemName: "link.badge.plus"),
        payload: .quicklink(id: "create"),
        primaryAction: CommandAction(id: "quicklink.create.open", title: "Create", behavior: OpenCommandSettingsAction(.quicklinks)),
        secondaryActions: []
    )

    private static let createNormalizedTitle = SearchScoring.normalize(createCommand.title)
    private static let createNormalizedKeywords = ["new quicklink", "add quicklink"]
    private static let createSearchableMask: UInt64 = (
        [createNormalizedTitle] + createNormalizedKeywords
    ).reduce(0) { $0 | SearchScoring.characterMask($1) }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let query = request.query.trimmingCharacters(in: .whitespaces)
        guard query.isEmpty == false else { return [] }
        let prepared = SearchScoring.PreparedQuery(query: query)
        let loweredQuery = query.lowercased()
        var results: [CommandResult] = []
        if SearchScoring.matches(
            prepared,
            searchableMask: Self.createSearchableMask,
            normalizedTitle: Self.createNormalizedTitle,
            normalizedSubtitle: nil,
            normalizedKeywords: Self.createNormalizedKeywords,
            normalizedAliases: [],
            customAliases: [],
            sensitivity: request.sensitivity
        ) {
            results.append(Self.createCommand)
        }

        let enabledEntries = store.loadEnabledIndexed()
        let hasCustomAliases = request.customAliases.isEmpty == false
        for entry in enabledEntries {
            let aliases = hasCustomAliases ? (request.customAliases[entry.resultID] ?? []) : []
            if entry.takesArgument, let argument = argument(in: query, loweredQuery: loweredQuery, for: entry) {
                results.append(result(for: entry, argument: argument, aliases: aliases))
                continue
            }
            guard SearchScoring.matches(
                prepared,
                searchableMask: entry.searchableMask,
                normalizedTitle: entry.normalizedName,
                normalizedSubtitle: nil,
                normalizedKeywords: [],
                normalizedAliases: entry.normalizedAliases,
                customAliases: aliases,
                sensitivity: request.sensitivity
            ) else { continue }
            results.append(result(for: entry, argument: nil, aliases: aliases))
        }
        return results
    }

    func defaultResults() async -> [CommandResult] { [Self.createCommand] }

    func fallbackResults(matching query: String, sensitivity _: SearchSensitivity) async -> [CommandResult] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty == false, let google = store.loadEnabledIndexed().first(where: { $0.link.id == "google" && $0.takesArgument }) else {
            return []
        }
        return [result(for: google, argument: query, aliases: [])]
    }

    private func argument(in query: String, loweredQuery: String, for entry: IndexedQuicklink) -> String? {
        if let prefix = entry.lowerKeywordPrefix, query.count > entry.link.keyword.count, loweredQuery.hasPrefix(prefix) {
            let argument = query.dropFirst(entry.link.keyword.count).trimmingCharacters(in: .whitespaces)
            if argument.isEmpty == false { return argument }
        }
        if let prefix = entry.lowerNamePrefix, query.count > entry.link.name.count, loweredQuery.hasPrefix(prefix) {
            let argument = query.dropFirst(entry.link.name.count).trimmingCharacters(in: .whitespaces)
            if argument.isEmpty == false { return argument }
        }
        return nil
    }

    private static let faviconHostRegex = try! NSRegularExpression(pattern: #"https?://[^/{}\s]+"#)

    static func faviconURL(for template: String) -> URL? {
        guard template.hasPrefix("http") else { return nil }
        let whole = NSRange(template.startIndex..<template.endIndex, in: template)
        guard let match = faviconHostRegex.firstMatch(in: template, range: whole),
              let range = Range(match.range, in: template) else { return nil }
        return URL(string: "\(template[range])/favicon.ico")
    }

    static let fileSearchLinkPrefix = "foundry://files/"

    private func result(for entry: IndexedQuicklink, argument: String?, aliases: [String]) -> CommandResult {
        let link = entry.link
        let id = entry.resultID
        let prefix = link.keyword.isEmpty ? link.name : link.keyword
        let isFileSearch = entry.isFileSearch
        let expanded = argument == nil && entry.takesArgument
            ? link.link
            : QuicklinkTemplate.expand(link.link, argument: argument ?? "", context: context())
        let primary: CommandAction
        let title: String
        if isFileSearch {
            title = argument.map { "\(link.name) for “\($0)”" } ?? link.name
            primary = CommandAction(id: "\(id).open", title: "Search Files", behavior: FillQueryAction(FileSearchProvider.prefix + (argument ?? "")))
        } else if entry.takesArgument && argument == nil {
            title = link.name
            primary = CommandAction(id: "\(id).fill", title: "Enter Query", behavior: FillQueryAction("\(prefix) "))
        } else {
            title = argument.map { "\(link.name) for “\($0)”" } ?? link.name
            let target = QuicklinkTemplate.target(expanded)
            let behavior: any ResultAction = link.openWithBundleID.map { OpenURLWithAppAction(url: target, bundleID: $0) } ?? OpenURLAction(target)
            primary = CommandAction(id: "\(id).open", title: "Open", behavior: behavior)
        }
        let subtitle = isFileSearch ? "Spotlight file search" : (entry.takesArgument && argument
            == nil ? "Type \(prefix) then your query" : Self.displayURL(link.link, argument: argument))
        let searchAliases = link.keyword.isEmpty ? aliases : aliases + [link.keyword]
        let normalizedAliases = aliases.isEmpty
            ? entry.normalizedAliases
            : aliases.map(SearchScoring.normalize) + entry.normalizedAliases
        return CommandResult(
            id: id,
            title: title,
            subtitle: subtitle,
            icon: CommandIcon(fallback: String(link.name.prefix(2)).uppercased(), systemName: isFileSearch ? "doc.text.magnifyingglass" : "link",
                remoteIconURL: link.useFavicon == false || siteIcons() == false ? nil : entry.faviconURL),
            searchAliases: searchAliases,
            searchKeywords: [],
            normalizedSearchTitle: argument == nil ? entry.normalizedName : SearchScoring.normalize(title),
            normalizedSearchSubtitle: SearchScoring.normalize(subtitle),
            normalizedSearchAliases: normalizedAliases,
            normalizedSearchKeywords: [],
            payload: .quicklink(id: link.id),
            primaryAction: primary,
            secondaryActions: [
                CommandAction(id: "\(id).copy", title: "Copy Link", behavior: CopyToClipboardAction(expanded)),
                CommandAction(id: "\(id).edit", title: "Edit Quicklink", behavior: EditQuicklinkAction()),
                CommandAction(id: "\(id).delete", title: "Delete Quicklink", behavior: DeleteQuicklinkAction(id: link.id))
            ]
        )
    }

    private static func displayURL(_ link: String, argument: String?) -> String {
        var display = QuicklinkTemplate.replacingArguments(in: link, with: argument ?? "")
        if let scheme = display.range(of: "://") {
            display.removeSubrange(display.startIndex..<scheme.upperBound)
        }
        if display.hasPrefix("www.") { display.removeFirst(4) }
        return display
    }
}
