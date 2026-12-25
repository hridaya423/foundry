import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuicklinksSettingsPane: View {
    var settings: SettingsStore
    var store: QuicklinkStore = .shared
    @State private var links: [Quicklink] = []
    @State private var editingID: Quicklink.ID?
    @State private var appNames: [String: String] = [:]
    @State private var error: String?
    @State private var confirmingRestore = false
    @State private var removed: (link: Quicklink, index: Int)?
    @State private var saveTask: Task<Void, Never>?
    @State private var hasLoaded = false
    @State private var hasPendingSave = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("""
                Type a keyword and your query, for example “g swift concurrency”. \
                Use {argument}, {clipboard}, {selection}, {date} or {time} in the link. {selection} needs Accessibility access.
                """)
                .font(FoundryTheme.bodySecondary)
                .foregroundStyle(FoundryTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsGroup {
                SettingsToggleRow(title: "Site icons",
                    subtitle: "Show each site’s icon in Quicklinks and Media Downloads. Foundry gets the icon from the site.",
                    isOn: settings.quicklinkSiteIcons, set: settings.updateQuicklinkSiteIcons)
            }

            SettingsGroup {
                if links.isEmpty {
                    Text("No quicklinks yet.")
                        .font(FoundryTheme.bodySecondary)
                        .foregroundStyle(FoundryTheme.textTertiary)
                        .padding(12)
                } else {
                    let lastID = links.last?.id
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(links) { link in
                            quicklinkRow(for: link)
                            if link.id != lastID { SettingsDivider() }
                        }
                    }
                }
            }

            if let removed {
                InlineNotice(level: .info, text: "Removed \u{201C}\(removed.link.name.isEmpty ? removed.link.link : removed.link.name)\u{201D}",
                    actionTitle: "Undo") {
                    links.insert(removed.link, at: min(removed.index, links.count))
                    self.removed = nil
                    populateAppNames(for: links)
                    flushSave(links)
                }
            }

            HStack {
                Button("Add Quicklink") {
                    let created = Quicklink(name: "", link: "")
                    links.append(created)
                    editingID = created.id
                    flushSave(links)
                }
                Button("Import from Raycast…", action: importRaycast)
                Spacer()
                Button("Restore Defaults…") { confirmingRestore = true }
            }
            .confirmationDialog("Replace your \(links.count) quicklinks with the defaults?", isPresented: $confirmingRestore) {
                Button("Replace", role: .destructive) {
                    editingID = nil
                    links = QuicklinkTemplate.defaults
                    populateAppNames(for: links)
                    flushSave(links)
                }
            } message: {
                Text("Quicklinks you added are removed. This can't be undone.")
            }

            if let error {
                SettingsNotice(text: LocalizedStringResource(stringLiteral: error), symbol: "exclamationmark.triangle")
            }
        }
        .onAppear {
            let loaded = store.load()
            links = loaded
            populateAppNames(for: loaded)
            hasLoaded = true
        }
        .onDisappear { flushPendingSave() }
        .onChange(of: links) { _, updated in
            guard hasLoaded else { return }
            populateAppNames(for: updated)
            scheduleSave(updated)
        }
    }

    @ViewBuilder
    private func quicklinkRow(for link: Quicklink) -> some View {
        let isEditing = editingID == link.id
        let resolvedApp = cachedAppName(for: link.openWithBundleID)
        HStack(spacing: 8) {
            if isEditing {
                field("Name", text: linkBinding(id: link.id, current: link.name, \.name))
                    .frame(width: 130)
                field("Keyword", text: linkBinding(id: link.id, current: link.keyword, \.keyword))
                    .frame(width: 64)
                field("https://example.com/search?q={argument}", text: linkBinding(id: link.id, current: link.link, \.link))
                if let app = resolvedApp {
                    Text("in \(app)")
                        .font(FoundryTheme.caption)
                        .foregroundStyle(FoundryTheme.textTertiary)
                        .lineLimit(1)
                }
                Button("Done") {
                    editingID = nil
                    flushSave(links)
                }
                .buttonStyle(.plain)
                .font(FoundryTheme.caption)
                .foregroundStyle(FoundryTheme.textSecondary)
            } else {
                Button {
                    editingID = link.id
                } label: {
                    HStack(spacing: 8) {
                        Text(link.name.isEmpty ? String(localized: "Untitled") : link.name)
                            .font(FoundryTheme.bodySecondary)
                            .foregroundStyle(link.name.isEmpty ? FoundryTheme.textTertiary : FoundryTheme.textPrimary)
                            .lineLimit(1)
                            .frame(width: 130, alignment: .leading)
                        Text(link.keyword)
                            .font(FoundryTheme.caption)
                            .foregroundStyle(FoundryTheme.textSecondary)
                            .lineLimit(1)
                            .frame(width: 64, alignment: .leading)
                        Text(link.link)
                            .font(FoundryTheme.bodySecondary)
                            .foregroundStyle(FoundryTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let app = resolvedApp {
                            Text("in \(app)")
                                .font(FoundryTheme.caption)
                                .foregroundStyle(FoundryTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(minHeight: FoundryTheme.Control.compact)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Toggle("", isOn: Binding(
                get: { link.isEnabled },
                set: { newValue in
                    updateLink(id: link.id) { $0.isEnabled = newValue }
                    flushSave(links)
                }
            ))
                .labelsHidden()
                .toggleStyle(FoundrySwitchStyle())
                .controlSize(.small)
                .accessibilityLabel("Enable \(link.name)")
            Menu {
                if isEditing {
                    Button("Done Editing") {
                        editingID = nil
                        flushSave(links)
                    }
                } else {
                    Button("Edit") { editingID = link.id }
                }
                Toggle("Show Site Icon", isOn: Binding(
                    get: { link.useFavicon != false },
                    set: { newValue in
                        updateLink(id: link.id) { $0.useFavicon = newValue ? nil : false }
                        flushSave(links)
                    }
                ))
                .disabled(settings.quicklinkSiteIcons == false)
                Button("Open With…") { pickApp(for: link.id) }
                if link.openWithBundleID != nil {
                    Button("Open With the Default App") {
                        updateLink(id: link.id) { $0.openWithBundleID = nil }
                        flushSave(links)
                    }
                }
                Divider()
                Button("Delete", role: .destructive) {
                    guard let index = links.firstIndex(where: { $0.id == link.id }) else { return }
                    if editingID == link.id { editingID = nil }
                    removed = (links.remove(at: index), index)
                    flushSave(links)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(FoundryTheme.Glyph.xs)
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .frame(width: FoundryTheme.Control.mini, height: FoundryTheme.Control.mini)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Options for \(link.name)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .opacity(link.isEnabled ? 1 : FoundryTheme.Alpha.half)
    }

    private func linkBinding<Value>(id: Quicklink.ID, current: Value, _ keyPath: WritableKeyPath<Quicklink, Value>) -> Binding<Value> {
        Binding(
            get: { current },
            set: { newValue in updateLink(id: id) { $0[keyPath: keyPath] = newValue } }
        )
    }

    private func updateLink(id: Quicklink.ID, mutate: (inout Quicklink) -> Void) {
        guard let index = links.firstIndex(where: { $0.id == id }) else { return }
        mutate(&links[index])
    }

    private func cachedAppName(for bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        return appNames[bundleID] ?? AppDisplayNameCache.appName(for: bundleID)
    }

    private func populateAppNames(for items: [Quicklink]) {
        for link in items {
            guard let bundleID = link.openWithBundleID, appNames[bundleID] == nil else { continue }
            appNames[bundleID] = AppDisplayNameCache.appName(for: bundleID)
        }
    }

    private func field(_ placeholder: LocalizedStringKey, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(FoundryTheme.bodySecondary)
            .foregroundStyle(FoundryTheme.textPrimary)
            .padding(.horizontal, 8)
            .frame(height: FoundryTheme.Control.compact)
            .background(FoundryTheme.fillHover, in: RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
    }

    private func scheduleSave(_ updated: [Quicklink]) {
        hasPendingSave = true
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard Task.isCancelled == false else { return }
            flushSave(updated)
        }
    }

    private func flushPendingSave() {
        saveTask?.cancel()
        saveTask = nil
        guard hasPendingSave else { return }
        flushSave(links)
    }

    private func flushSave(_ updated: [Quicklink]) {
        saveTask?.cancel()
        saveTask = nil
        hasPendingSave = false
        save(updated)
    }

    private func save(_ updated: [Quicklink]) {
        do {
            try store.save(updated.filter { $0.name.isEmpty == false || $0.link.isEmpty == false })
            error = nil
        } catch {
            self.error = String(localized: "Quicklinks could not be saved: \(error.localizedDescription)")
        }
    }

    private func pickApp(for linkID: Quicklink.ID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        Task { @MainActor in
            guard await runFilePanelAsSheet(panel), let url = panel.url,
                  let bundleID = Bundle(url: url)?.bundleIdentifier,
                  let index = links.firstIndex(where: { $0.id == linkID }) else { return }
            links[index].openWithBundleID = bundleID
            appNames[bundleID] = AppDisplayNameCache.appName(for: bundleID)
            flushSave(links)
        }
    }

    static func appName(for bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        return AppDisplayNameCache.appName(for: bundleID)
    }

    private func importRaycast() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        Task { @MainActor in
            await importRaycastPanel(panel)
        }
    }

    private func importRaycastPanel(_ panel: NSOpenPanel) async {
        guard await runFilePanelAsSheet(panel), let url = panel.url else { return }
        do {
            let imported = try QuicklinkTemplate.importRaycast(Data(contentsOf: url))
            let existing = Set(links.map(\.link))
            links.append(contentsOf: imported.filter { existing.contains($0.link) == false })
            populateAppNames(for: links)
            flushSave(links)
        } catch {
            self.error = String(localized: "That file isn’t a Raycast Quicklinks export.")
        }
    }
}
