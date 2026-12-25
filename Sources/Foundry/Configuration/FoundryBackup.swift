import Foundation
import FoundryServices

struct FoundryBackup: Codable, Equatable, Sendable {
    static let formatID = "foundry-backup"
    static let currentVersion = 1
    static let fileExtension = "foundrybackup"

    var format: String
    var version: Int
    var createdAt: Date
    var appVersion: String
    var files: [String: Data] {
        didSet { decodedConfig = nil }
    }
    var scriptDirectories: [String]
    private(set) var decodedConfig: FoundryConfig?

    enum CodingKeys: String, CodingKey {
        case format, version, createdAt, appVersion, files, scriptDirectories
    }

    init(
        format: String,
        version: Int,
        createdAt: Date,
        appVersion: String,
        files: [String: Data],
        scriptDirectories: [String],
        decodedConfig: FoundryConfig? = nil
    ) {
        self.format = format
        self.version = version
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.files = files
        self.scriptDirectories = scriptDirectories
        self.decodedConfig = decodedConfig
    }

    static func == (lhs: FoundryBackup, rhs: FoundryBackup) -> Bool {
        lhs.format == rhs.format
            && lhs.version == rhs.version
            && lhs.createdAt == rhs.createdAt
            && lhs.appVersion == rhs.appVersion
            && lhs.files == rhs.files
            && lhs.scriptDirectories == rhs.scriptDirectories
    }

    struct Locations {
        var config: URL
        var snippets: URL
        var quicklinks: URL
        var usage: URL

        static var standard: Locations {
            Locations(config: ConfigService.configURL, snippets: FileSnippetStore().url, quicklinks: QuicklinkStore().url, usage: UsageRankingStore.usageURL)
        }

        var byName: [String: URL] {
            ["config.json": config, "snippets.json": snippets, "quicklinks.json": quicklinks, "usage.json": usage]
        }
    }

    static func make(locations: Locations = .standard, scriptDirectories: [String], appVersion: String, now: Date = Date()) throws -> FoundryBackup {
        var files: [String: Data] = [:]
        for (name, url) in locations.byName where FileManager.default.fileExists(atPath: url.path) {
            files[name] = try Data(contentsOf: url)
        }
        return FoundryBackup(format: formatID, version: currentVersion, createdAt: now, appVersion: appVersion, files: files,
            scriptDirectories: scriptDirectories)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    private struct EmptyJSONValue: Decodable {}

    private struct TrustedScriptsOnly: Decodable {
        struct Local: Decodable {
            var trustedScriptDirectories: [String]?
        }
        var localState: Local?
    }

    static func decode(_ data: Data) throws -> FoundryBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = BestEffort.attempt("decode backup") {
            try decoder.decode(FoundryBackup.self, from: data)
        }
        guard var backup = decoded, backup.format == formatID else { throw BackupError.notABackup }
        guard backup.version <= currentVersion else { throw BackupError.newerVersion }
        let known = Set(Locations.standard.byName.keys)
        let entryDecoder = JSONDecoder()
        for (name, contents) in backup.files {
            guard known.contains(name) else { throw BackupError.damaged(name) }
            let valid: Bool
            switch name {
            case "config.json":
                let config = BestEffort.attempt("validate backup config.json") {
                    try FoundryConfigMigration.migrate(contents)
                }
                if let config, let bare = Self.bareHotkey(in: config) { throw BackupError.bareHotkey(bare) }
                backup.decodedConfig = config
                valid = config != nil
            case "snippets.json":
                valid = BestEffort.attempt("validate backup snippets.json") {
                    try entryDecoder.decode([StoredSnippet].self, from: contents)
                } != nil
            case "quicklinks.json":
                valid = BestEffort.attempt("validate backup quicklinks.json") {
                    try entryDecoder.decode([Quicklink].self, from: contents)
                } != nil
            default:
                valid = BestEffort.attempt("validate backup \(name)") {
                    try entryDecoder.decode([String: EmptyJSONValue].self, from: contents)
                } != nil
            }
            guard valid else { throw BackupError.damaged(name) }
        }
        return backup
    }

    func restore(
        to locations: Locations = .standard,
        scripts: ScriptDirectoryStore = .shared,
        now: Date = Date(),
        currentTrustedScriptDirectories: [String]? = nil,
        write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) throws {
        let fileManager = FileManager.default
        var replaced: [(url: URL, saved: URL?)] = []
        do {
            for (name, url) in locations.byName.sorted(by: { $0.key < $1.key }) {
                guard var contents = files[name] else { continue }
                if name == "config.json" {
                    contents = try Self.keepingLocalTrust(
                        contents,
                        decodedConfig: decodedConfig,
                        at: url,
                        currentTrustedScriptDirectories: currentTrustedScriptDirectories
                    )
                }
                try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let saved = fileManager.fileExists(atPath: url.path) ? try fileManager.setAside(url, label: "pre-import", moving: false, now: now) : nil
                replaced.append((url, saved))
                try write(contents, url)
            }
        } catch {
            for (url, saved) in replaced.reversed() {
                BestEffort.attempt("roll back \(url.lastPathComponent)") {
                    if let saved {
                        _ = try fileManager.replaceItemAt(url, withItemAt: saved, backupItemName: nil, options: [])
                        try fileManager.copyItem(at: url, to: saved)
                    } else if fileManager.fileExists(atPath: url.path) {
                        try fileManager.removeItem(at: url)
                    }
                }
            }
            throw error
        }
        scripts.directories = scriptDirectories
    }

    private static func keepingLocalTrust(
        _ contents: Data,
        decodedConfig: FoundryConfig?,
        at url: URL,
        currentTrustedScriptDirectories: [String]?
    ) throws -> Data {
        let localTrust: [String]
        if let currentTrustedScriptDirectories {
            localTrust = currentTrustedScriptDirectories
        } else if FileManager.default.fileExists(atPath: url.path) {
            let existing = BestEffort.attempt("read current config for script trust") {
                try JSONDecoder().decode(TrustedScriptsOnly.self, from: Data(contentsOf: url))
            }
            localTrust = existing?.localState?.trustedScriptDirectories ?? []
        } else {
            localTrust = []
        }
        var config = try decodedConfig ?? FoundryConfigMigration.migrate(contents)
        if config.localState.trustedScriptDirectories == localTrust {
            return contents
        }
        config.localState.trustedScriptDirectories = localTrust
        return try JSONEncoder().encode(config)
    }

    /// What an import would change that can send data or run code: shortcuts, AI endpoints and script folders.
    func sensitiveChanges(from current: FoundryConfig, scriptDirectories currentScripts: [String]) -> [String] {
        var changes: [String] = []
        if let config = decodedConfig ?? files["config.json"].flatMap({ try? FoundryConfigMigration.migrate($0) }) {
            if config.hotkey != current.hotkey {
                changes.append(String(localized: "Launcher shortcut becomes \(config.hotkey.displayName)"))
            }
            let shortcuts = config.commandPreferences.compactMap { id, preference in
                preference.globalHotkey.flatMap { $0 == current.commandPreferences[id]?.globalHotkey ? nil : "\($0.displayName) for \(id)" }
            }.sorted()
            if shortcuts.isEmpty == false {
                changes.append(String(localized: "Global shortcuts: \(shortcuts.joined(separator: ", "))"))
            }
            let knownEndpoints = Set(current.ai.profiles.compactMap(\.endpoint))
            let endpoints = Set(config.ai.profiles.compactMap(\.endpoint)).subtracting(knownEndpoints).sorted()
            if endpoints.isEmpty == false {
                changes.append(String(localized: "AI endpoints: \(endpoints.joined(separator: ", "))"))
            }
        }
        let folders = scriptDirectories.filter { currentScripts.contains($0) == false }
        if folders.isEmpty == false {
            changes.append(String(localized: "Script folders: \(folders.joined(separator: ", "))"))
        }
        return changes
    }

    private static func bareHotkey(in config: FoundryConfig) -> String? {
        if config.hotkey.modifiers == 0 { return config.hotkey.displayName }
        return config.commandPreferences.values.compactMap(\.globalHotkey).first { $0.modifiers == 0 }?.displayName
    }

    enum BackupError: LocalizedError, Equatable {
        case notABackup
        case newerVersion
        case damaged(String)
        case bareHotkey(String)

        var errorDescription: String? {
            switch self {
            case .notABackup: "This file isn't a Foundry backup."
            case .newerVersion: "This backup was made by a newer version of Foundry."
            case let .damaged(name): "The backup's \(name) is damaged."
            case let .bareHotkey(key): "The backup sets \(key) as a global shortcut with no modifier key, so Foundry won't import it."
            }
        }
    }
}

extension FileManager {
    @discardableResult
    func setAside(_ url: URL, label: String, moving: Bool, now: Date = Date()) throws -> URL {
        let stamp = now.formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
        let name = "\(url.lastPathComponent).\(label)-\(stamp)"
        var aside = url.deletingLastPathComponent().appendingPathComponent(name)
        var attempt = 2
        while fileExists(atPath: aside.path) {
            aside = url.deletingLastPathComponent().appendingPathComponent("\(name)-\(attempt)")
            attempt += 1
        }
        if moving { try moveItem(at: url, to: aside) } else { try copyItem(at: url, to: aside) }
        return aside
    }
}
