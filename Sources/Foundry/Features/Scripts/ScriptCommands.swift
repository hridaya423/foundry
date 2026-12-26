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
        for line in contents.split(maxSplits: 40, omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(40) {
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

struct ScriptDirectorySnapshot: Sendable {
    private struct FileStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        static func read(path: String, regularOnly: Bool = false) -> FileStamp? {
            var info = stat()
            guard stat(path, &info) == 0, !regularOnly || info.st_mode & S_IFMT == S_IFREG else { return nil }
            return FileStamp(
                device: info.st_dev,
                inode: info.st_ino,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec,
                ctimeSec: info.st_ctimespec.tv_sec,
                ctimeNsec: info.st_ctimespec.tv_nsec
            )
        }
    }

    private let directory: String
    private let modified: FileStamp?
    private let files: [(path: String, stamp: FileStamp)]

    init(_ directory: String) {
        self.directory = directory
        self.modified = FileStamp.read(path: directory)
        let names = FileManager.default.contentsOfDirectoryIfPresent(atPath: directory) ?? []
        self.files = names.sorted().compactMap { name in
            guard !name.hasPrefix(".") else { return nil }
            let path = (directory as NSString).appendingPathComponent(name)
            guard let stamp = FileStamp.read(path: path, regularOnly: true) else { return nil }
            return (path, stamp)
        }
    }

    func isCurrent(checkFiles: Bool) -> Bool {
        guard FileStamp.read(path: directory) == modified else { return false }
        // In-place edits and chmod leave the parent directory timestamp unchanged.
        return !checkFiles || files.allSatisfy { FileStamp.read(path: $0.path, regularOnly: true) == $0.stamp }
    }

    func scan() -> [ScriptCommand] {
        files.compactMap { path, _ in
            guard FileManager.default.isExecutableFile(atPath: path),
                  let handle = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 8 * 1024) else { return nil }
            return ScriptDirectives.parse(String(decoding: data, as: UTF8.self), path: path)
        }
    }
}

final class ScriptCommandProvider: CommandProvider, Sendable {
    private static let normalizedScriptKeywords = ["script"]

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
        let snapshot: ScriptDirectorySnapshot
        var expires: ContinuousClock.Instant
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
        let arguments = (argument ?? "").split(maxSplits: max(0, script.arguments.count - 1), whereSeparator: \.isWhitespace).map(String.init)
        let primary: CommandAction
        let subtitle: String
        if let missing = script.arguments.dropFirst(arguments.count).first(where: { !$0.optional }) {
            let input = script.title + (argument.map { " " + $0 } ?? "") + " "
            primary = CommandAction(id: "\(id).fill", title: "Enter \(missing.placeholder)", behavior: FillQueryAction(input))
            subtitle = "Type \(script.arguments.map(\.placeholder).joined(separator: ", "))"
        } else {
            primary = CommandAction(
                id: "\(id).run",
                title: "Run Script",
                behavior: RunScriptAction(path: script.path, arguments: arguments, mode: script.mode)
            )
            subtitle = script.packageName ?? "Script Command"
        }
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
        indexedScripts().map(\.script)
    }

    private func indexedScripts() -> [IndexedScript] {
        let directories = store.directories
        if directories.count == 1, let directory = directories.first {
            return cachedDirectory(for: directory).entries
        }
        return directories.flatMap { cachedDirectory(for: $0).entries }
    }

    private func cachedDirectory(for directory: String) -> CachedDirectory {
        let now = ContinuousClock.now
        if let cached = cache.withLock({ $0[directory] }) {
            let recheck = now >= cached.expires
            if cached.snapshot.isCurrent(checkFiles: recheck) {
                if recheck {
                    cache.withLock { $0[directory]?.expires = now + .seconds(1) }
                }
                return cached
            }
        }
        let snapshot = ScriptDirectorySnapshot(directory)
        let entry = CachedDirectory(snapshot: snapshot, expires: now + .seconds(1), entries: snapshot.scan().map(IndexedScript.init))
        cache.withLock { $0[directory] = entry }
        return entry
    }

    static func scan(_ directory: String) -> [ScriptCommand] {
        ScriptDirectorySnapshot(directory).scan()
    }
}
