import Darwin
import Foundation
import FoundryDomain
import FoundryServices
import os

enum ScriptOutputMode: String, Codable, Hashable, Sendable {
    case silent, compact, fullOutput, inline
}

struct ScriptArgument: Hashable, Sendable {
    let placeholder: String
    let optional: Bool
}

struct ScriptCommand: Hashable, Sendable {
    let path: String
    let title: String
    let mode: ScriptOutputMode
    let packageName: String?
    let icon: String?
    let arguments: [ScriptArgument]
    let warnings: [String]
}

enum ScriptDirectives {
    static let known: Set<String> = [
        "schemaVersion", "title", "mode", "packageName", "icon", "iconDark",
        "argument1", "argument2", "argument3", "refreshTime", "currentDirectoryPath",
        "needsConfirmation", "author", "authorURL", "description",
    ]

    static func parse(_ contents: String, path: String) -> ScriptCommand? {
        var values: [String: String] = [:]
        var warnings: [String] = []
        for line in contents.split(separator: "\n", omittingEmptySubsequences: false).prefix(40) {
            guard let range = line.range(of: "@raycast.") else { continue }
            let rest = line[range.upperBound...]
            let key = String(rest.prefix { $0.isLetter || $0.isNumber })
            let value = rest.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            if known.contains(key) { values[key] = value } else { warnings.append("Unknown directive @raycast.\(key) ignored") }
        }
        guard let title = values["title"], title.isEmpty == false else { return nil }
        let arguments = ["argument1", "argument2", "argument3"].compactMap { key -> ScriptArgument? in
            guard let json = values[key]?.data(using: .utf8) else { return nil }
            let raw = BestEffort.attempt("parse @raycast.\(key) directive") {
                try JSONSerialization.jsonObject(with: json)
            }
            guard let object = raw as? [String: Any] else { return nil }
            return ScriptArgument(placeholder: object["placeholder"] as? String ?? "Argument", optional: object["optional"] as? Bool ?? false)
        }
        return ScriptCommand(
            path: path,
            title: title,
            mode: values["mode"].flatMap(ScriptOutputMode.init(rawValue:)) ?? .compact,
            packageName: values["packageName"],
            icon: values["icon"],
            arguments: arguments,
            warnings: warnings
        )
    }
}

final class ScriptDirectoryStore: Sendable {
    static let shared = ScriptDirectoryStore()
    static let defaultDirectory = ConfigService.configURL.deletingLastPathComponent().appendingPathComponent("scripts").path

    private let localState: LocalStateStore

    init(localState: LocalStateStore = .shared) {
        self.localState = localState
    }

    var directories: [String] {
        get { localState.get(\.scriptDirectories) ?? [Self.defaultDirectory] }
        set {
            let removed = Set(directories.map(Self.canonical)).subtracting(newValue.map(Self.canonical))
            localState.update { state in
                state.scriptDirectories = newValue
                state.trustedScriptDirectories.removeAll(where: removed.contains)
            }
        }
    }

    func isTrusted(_ directory: String) -> Bool {
        Set(localState.get(\.trustedScriptDirectories)).contains(Self.canonical(directory))
    }

    func setTrusted(_ trusted: Bool, for directory: String) {
        let canonical = Self.canonical(directory)
        localState.update { state in
            var set = Set(state.trustedScriptDirectories)
            if trusted { set.insert(canonical) } else { set.remove(canonical) }
            state.trustedScriptDirectories = set.sorted()
        }
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}

final class ScriptCommandProvider: CommandProvider, Sendable {
    private static let normalizedScriptKeywords = ["script"]

    private struct DirectoryStat: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int

        static func read(path: String) -> DirectoryStat? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return DirectoryStat(
                device: info.st_dev,
                inode: info.st_ino,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec
            )
        }
    }

    private struct IndexedScript: Sendable {
        let script: ScriptCommand
        let commandID: String
        let normalizedTitle: String
        let normalizedPackageName: String?
        let titleLowerPrefix: String
        let hasArguments: Bool

        init(_ script: ScriptCommand) {
            self.script = script
            self.commandID = "script.\(script.path)"
            self.normalizedTitle = SearchScoring.normalize(script.title)
            self.normalizedPackageName = script.packageName.map(SearchScoring.normalize)
            self.titleLowerPrefix = script.title.lowercased() + " "
            self.hasArguments = script.arguments.isEmpty == false
        }
    }

    private struct CachedDirectory: Sendable {
        let modified: DirectoryStat?
        let expires: ContinuousClock.Instant
        let scripts: [ScriptCommand]
        let entries: [IndexedScript]
    }

    let id = "foundry.scripts"
    private let store: ScriptDirectoryStore
    private let cache = OSAllocatedUnfairLock<[String: CachedDirectory]>(initialState: [:])

    init(store: ScriptDirectoryStore = .shared) {
        self.store = store
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let query = request.query.trimmingCharacters(in: .whitespaces)
        guard query.isEmpty == false else { return [] }
        let prepared = SearchScoring.PreparedQuery(query: query)
        let queryLower = query.lowercased()
        let customAliases = request.customAliases

        return indexedScripts().compactMap { entry in
            let script = entry.script
            let aliases = customAliases[entry.commandID] ?? []
            if entry.hasArguments, queryLower.hasPrefix(entry.titleLowerPrefix) {
                let argument = query.dropFirst(script.title.count).trimmingCharacters(in: .whitespaces)
                return result(script, id: entry.commandID, aliases: aliases, argument: argument)
            }
            let normalizedAliases = aliases.isEmpty ? [] : aliases.map(SearchScoring.normalize)
            guard SearchScoring.matchPrepared(
                query: prepared,
                normalizedTitle: entry.normalizedTitle,
                normalizedSubtitle: entry.normalizedPackageName,
                normalizedKeywords: Self.normalizedScriptKeywords,
                normalizedAliases: normalizedAliases,
                sensitivity: request.sensitivity
            ) != nil else { return nil }
            return result(script, id: entry.commandID, aliases: aliases, argument: nil)
        }
    }

    private func result(_ script: ScriptCommand, id: String, aliases: [String], argument: String?) -> CommandResult {
        let needsArgument = script.arguments.contains { $0.optional == false } && (argument ?? "").isEmpty
        let primary = needsArgument
            ? CommandAction(id: "\(id).fill", title: "Enter \(script.arguments[0].placeholder)", behavior: FillQueryAction("\(script.title) "))
            : CommandAction(
                id: "\(id).run",
                title: "Run Script",
                behavior: RunScriptAction(path: script.path, arguments: argument.map { [$0] } ?? [], mode: script.mode)
            )
        let subtitle = needsArgument ? "Type \(script.arguments.map(\.placeholder).joined(separator: ", "))" : (script.packageName ?? "Script Command")
        return CommandResult(
            id: id,
            title: argument.map { "\(script.title) “\($0)”" } ?? script.title,
            subtitle: subtitle,
            icon: CommandIcon(fallback: script.icon.map { String($0.prefix(2)) } ?? "SH", systemName: "terminal"),
            searchAliases: aliases,
            searchKeywords: ["script"],
            payload: .script(path: script.path),
            primaryAction: primary,
            secondaryActions: [
                CommandAction(id: "\(id).reveal", title: "Show in Finder", behavior: RevealFileAction(path: script.path)),
                CommandAction(id: "\(id).copy-path", title: "Copy Path", behavior: CopyToClipboardAction(script.path))
            ]
        )
    }

    func scripts() -> [ScriptCommand] {
        let directories = store.directories
        if directories.count == 1, let directory = directories.first {
            return cachedDirectory(for: directory).scripts
        }
        return directories.flatMap { cachedDirectory(for: $0).scripts }
    }

    private func indexedScripts() -> [IndexedScript] {
        let directories = store.directories
        if directories.count == 1, let directory = directories.first {
            return cachedDirectory(for: directory).entries
        }
        return directories.flatMap { cachedDirectory(for: $0).entries }
    }

    private func cachedDirectory(for directory: String) -> CachedDirectory {
        let modified = DirectoryStat.read(path: directory)
        if let cached = cache.withLock({ $0[directory] }), cached.modified == modified, .now < cached.expires {
            return cached
        }
        let scripts = Self.scan(directory)
        // In-place edits and chmod leave the parent directory timestamp unchanged.
        let entry = CachedDirectory(modified: modified, expires: .now + .seconds(1), scripts: scripts, entries: scripts.map(IndexedScript.init))
        cache.withLock { $0[directory] = entry }
        return entry
    }

    static func scan(_ directory: String) -> [ScriptCommand] {
        let files = FileManager.default.contentsOfDirectoryIfPresent(atPath: directory) ?? []
        return files.sorted().compactMap { name in
            let path = (directory as NSString).appendingPathComponent(name)
            guard name.hasPrefix(".") == false, FileManager.default.isExecutableFile(atPath: path),
                  let handle = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? handle.close() }
            let head = String(decoding: handle.readData(ofLength: 8 * 1024), as: UTF8.self)
            return ScriptDirectives.parse(head, path: path)
        }
    }
}
