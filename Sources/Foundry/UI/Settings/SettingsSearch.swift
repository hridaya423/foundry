import Foundation

struct SettingItem: Identifiable, Equatable {
    let title: String
    let keywords: [String]
    let pane: SettingsCategory
    let anchorID: String

    var id: String { "\(anchorID).\(title)" }
}

enum SettingsSearch {
    static let items: [SettingItem] = [
        SettingItem(title: "Global shortcut", keywords: ["hotkey", "keyboard", "option space", "command space", "spotlight"], pane: .general,
            anchorID: "general.hotkey"),
        SettingItem(title: "Show in menu bar", keywords: ["menubar", "status item", "icon"], pane: .general, anchorID: "general.system"),
        SettingItem(title: "Launch at login", keywords: ["startup", "login item", "open at login"], pane: .general, anchorID: "general.system"),
        SettingItem(title: "Main browser", keywords: ["safari", "chrome", "arc", "brave", "firefox", "tabs", "history"], pane: .browser,
            anchorID: "browser.main"),
        SettingItem(title: "Return to Home after", keywords: ["pop to root", "reset", "restore", "reopen", "remember mode"],
            pane: .general, anchorID: "general.popToRoot"),
        SettingItem(title: "Home layout", keywords: ["compact", "window mode", "size", "search bar only", "full list", "expanded"],
            pane: .general, anchorID: "general.compact"),
        SettingItem(title: "Search sensitivity", keywords: ["fuzzy", "matching", "results"], pane: .general, anchorID: "general.sensitivity"),
        SettingItem(title: "Snippet expansion", keywords: ["snippets", "keywords", "text expansion", "accessibility", "excluded apps"],
            pane: .snippets, anchorID: "snippets.expansion"),
        SettingItem(title: "Snippet library", keywords: ["snippets", "import", "raycast", "json"], pane: .snippets,
            anchorID: "snippets.library"),
        SettingItem(title: "Search folders", keywords: ["file search", "files", "spotlight", "folders", "scope"], pane: .fileSearch,
            anchorID: "fileSearch.folders"),
        SettingItem(title: "Skipped folders", keywords: ["file search", "exclude", "ignore", "node_modules", "library"], pane: .fileSearch,
            anchorID: "fileSearch.folders"),
        SettingItem(title: "Permissions", keywords: ["accessibility", "automation", "privacy", "grant", "allow"], pane: .permissions,
            anchorID: "permissions.list"),
        SettingItem(title: "Panel contrast", keywords: ["theme", "transparency", "glass", "intensity", "appearance"], pane: .general,
            anchorID: "general.contrast"),
        SettingItem(title: "Commands", keywords: ["aliases", "hotkeys", "favorites", "enable", "disable"], pane: .commands,
            anchorID: "commands.list"),
        SettingItem(title: "Window layout shortcuts", keywords: ["window", "tiling", "rectangle", "hotkeys", "left half", "maximize"],
            pane: .commands, anchorID: "commands.windowHotkeys"),
        SettingItem(title: "When nothing matches", keywords: ["fallback", "no results", "ask ai", "google", "define", "dictionary"],
            pane: .commands, anchorID: "commands.fallbacks"),
        SettingItem(title: "Quicklinks", keywords: ["links", "bookmarks", "search engines", "url", "raycast import", "keyword"], pane: .quicklinks,
            anchorID: "quicklinks.list"),
        SettingItem(title: "Script folders", keywords: ["scripts", "script commands", "raycast", "bash", "trust", "shell"], pane: .scripts,
            anchorID: "scripts.folders"),
        SettingItem(title: "Agent event socket", keywords: ["agents", "claude", "codex", "hooks", "observation"], pane: .agents, anchorID: "agents.socket"),
        SettingItem(title: "Provider bridges", keywords: ["agents", "install", "integration", "plugin"], pane: .agents, anchorID: "agents.bridges"),
        SettingItem(title: "AI provider", keywords: ["model", "api key", "openai", "anthropic", "ollama", "chatgpt", "quick ai"], pane: .ai,
            anchorID: "ai.provider"),
        SettingItem(title: "Home widgets", keywords: ["widgets", "strip", "weather", "stock", "cpu", "memory", "disk"], pane: .widgets,
            anchorID: "widgets.strip"),
        SettingItem(title: "Pause clipboard capture", keywords: ["clipboard", "history", "pause"], pane: .clipboard, anchorID: "clipboard.history"),
        SettingItem(title: "Clipboard retention", keywords: ["clipboard", "retain", "limit", "items", "history size"], pane: .clipboard,
            anchorID: "clipboard.history"),
        SettingItem(title: "Clipboard excluded apps", keywords: ["clipboard", "privacy", "password", "ignore"], pane: .clipboard,
            anchorID: "clipboard.history"),
        SettingItem(title: "Config folder", keywords: ["json", "file", "reveal", "configuration"], pane: .advanced, anchorID: "advanced.config"),
        SettingItem(title: "Backup and import", keywords: ["export", "import", "backup", "restore", "transfer", "migrate"], pane: .advanced,
            anchorID: "advanced.backup"),
        SettingItem(title: "Reset settings", keywords: ["defaults", "restore", "configuration"], pane: .advanced, anchorID: "advanced.reset"),
        SettingItem(title: "Version", keywords: ["about", "build", "update"], pane: .about, anchorID: "about.version"),
        SettingItem(title: "Check for updates", keywords: ["update", "new version", "release", "github"], pane: .about, anchorID: "about.updates")
    ]

    private struct IndexedItem {
        let item: SettingItem
        let fields: [String]
        let asciiHaystack: [UInt8]
        let isASCII: Bool
    }

    private static let indexedItems: [IndexedItem] = items.map { item in
        let fields = [item.title, item.pane.title] + item.keywords
        let isASCII = fields.allSatisfy { $0.utf8.allSatisfy { $0 < 128 } }
        var bytes: [UInt8] = []
        if isASCII {
            bytes.reserveCapacity(fields.reduce(0) { $0 + $1.utf8.count + 1 })
            for (idx, field) in fields.enumerated() {
                if idx > 0 { bytes.append(0) }
                for byte in field.utf8 {
                    bytes.append(byte >= 65 && byte <= 90 ? byte &+ 32 : byte)
                }
            }
        }
        return IndexedItem(item: item, fields: fields, asciiHaystack: bytes, isASCII: isASCII)
    }

    static func matches(_ query: String) -> [SettingItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.isEmpty == false else { return [] }
        var needleBytes: [UInt8] = []
        var needleIsASCII = true
        needleBytes.reserveCapacity(needle.utf8.count)
        for byte in needle.utf8 {
            if byte >= 128 || byte == 0 {
                needleIsASCII = false
                break
            }
            needleBytes.append(byte >= 65 && byte <= 90 ? byte &+ 32 : byte)
        }
        var results: [SettingItem] = []
        for entry in indexedItems {
            if needleIsASCII && entry.isASCII {
                if containsASCII(needleBytes, in: entry.asciiHaystack) {
                    results.append(entry.item)
                }
            } else if entry.fields.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) {
                results.append(entry.item)
            }
        }
        return results
    }

    private static func containsASCII(_ needle: [UInt8], in haystack: [UInt8]) -> Bool {
        let nCount = needle.count
        let hCount = haystack.count
        guard nCount > 0, nCount <= hCount else { return false }
        let first = needle[0]
        let limit = hCount - nCount
        var i = 0
        while i <= limit {
            if haystack[i] == first {
                var j = 1
                while j < nCount && haystack[i &+ j] == needle[j] {
                    j &+= 1
                }
                if j == nCount { return true }
            }
            i &+= 1
        }
        return false
    }
}
