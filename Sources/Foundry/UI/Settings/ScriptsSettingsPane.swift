import AppKit
import os
import SwiftUI
import FoundryServices

struct ScriptsSettingsPane: View {
    nonisolated private static let countCache = OSAllocatedUnfairLock<[String: (modified: Date, count: Int)]>(initialState: [:])

    var store: ScriptDirectoryStore = .shared
    @State private var directories: [String] = []
    @State private var trusted: Set<String> = []
    @State private var scriptCounts: [String: Int] = [:]
    @State private var scanTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                "Foundry runs Raycast-compatible Script Commands: executable files with a “# @raycast.title” line. Scripts run as you, so a folder " +
                    "must be trusted before its first run.")
                .font(FoundryTheme.bodySecondary)
                .foregroundStyle(FoundryTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsGroup {
                let lastDirectory = directories.last
                ForEach(directories, id: \.self) { directory in
                    let count = scriptCounts[directory] ?? 0
                    HStack(spacing: 10) {
                        SettingsLabel(
                            title: LocalizedStringResource(stringLiteral: (directory as NSString).lastPathComponent),
                            subtitle: """
                                ^[\(count) script](inflect: true) · \
                                \((directory as NSString).abbreviatingWithTildeInPath)
                                """
                        )
                        Spacer()
                        Text("Trusted")
                            .font(FoundryTheme.bodySecondary)
                            .foregroundStyle(FoundryTheme.textSecondary)
                            .accessibilityHidden(true)
                        Toggle("Trusted", isOn: Binding(
                            get: { trusted.contains(directory) },
                            set: { store.setTrusted($0, for: directory); reload(rescan: false) }
                        ))
                        .toggleStyle(FoundrySwitchStyle())
                        .controlSize(.small)
                        .accessibilityLabel("Trust \((directory as NSString).lastPathComponent)")
                        SettingsIconButton(symbol: "folder", label: "Open \(directory)") {
                            createIfNeeded(directory)
                            NSWorkspace.shared.open(URL(fileURLWithPath: directory))
                        }
                        SettingsIconButton(symbol: "minus", label: "Remove \(directory)") {
                            store.directories = directories.filter { $0 != directory }
                            scriptCounts.removeValue(forKey: directory)
                            reload(rescan: false)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    if directory != lastDirectory { SettingsDivider() }
                }
            }

            HStack(spacing: 8) {
                Button("Add Folder…", action: addFolder)
                Button("Refresh") { reload(rescan: true, forceScan: true) }
            }
        }
        .onAppear { reload(rescan: true) }
        .onDisappear {
            scanTask?.cancel()
            scanTask = nil
        }
    }

    nonisolated static func cachedScriptCount(for directory: String, forceScan: Bool = false) -> Int {
        let modified = FileManager.default.attributesIfPresent(atPath: directory)?[.modificationDate] as? Date
        if forceScan == false, let modified, let cached = countCache.withLock({ $0[directory] }), cached.modified == modified {
            return cached.count
        }
        let count = ScriptCommandProvider.scan(directory).count
        if let modified {
            countCache.withLock { $0[directory] = (modified, count) }
        } else {
            _ = countCache.withLock { $0.removeValue(forKey: directory) }
        }
        return count
    }

    nonisolated static func clearCountCacheForTesting() {
        countCache.withLock { $0.removeAll() }
    }

    private func reload(rescan: Bool, forceScan: Bool = false) {
        let updated = store.directories
        directories = updated
        trusted = Set(updated.filter(store.isTrusted))
        guard rescan else { return }
        refreshScriptCounts(for: updated, forceScan: forceScan)
    }

    private func refreshScriptCounts(for targets: [String], forceScan: Bool) {
        scanTask?.cancel()
        scanTask = Task {
            let counts = await Task.detached(priority: .utility) {
                var result: [String: Int] = [:]
                result.reserveCapacity(targets.count)
                for directory in targets {
                    if Task.isCancelled { return result }
                    result[directory] = ScriptsSettingsPane.cachedScriptCount(for: directory, forceScan: forceScan)
                }
                return result
            }.value
            guard Task.isCancelled == false else { return }
            scriptCounts = counts
        }
    }

    private func createIfNeeded(_ directory: String) {
        BestEffort.attempt("create scripts directory") {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        Task { @MainActor in
            guard await runFilePanelAsSheet(panel), let url = panel.url,
                  directories.contains(url.path) == false else { return }
            store.directories = directories + [url.path]
            reload(rescan: true)
        }
    }
}
