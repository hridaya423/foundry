import AppKit
import Darwin
import Foundation
import Observation
import FoundryDomain

@MainActor
@Observable
final class SnippetState {
    var query = "" {
        didSet { keepSelectionValid() }
    }
    private(set) var items: [StoredSnippet] = []
    var selectedID: String?
    private(set) var persistenceError: String? = nil
    private let store: any SnippetStore
    private let localState: LocalStateStore
    private let contentLimit = 65_536
    private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var loadedFileStamp: SnippetFileStamp?
    @ObservationIgnored private var visibleItemsCache: [StoredSnippet]?
    @ObservationIgnored private var visibleItemsCacheKey: (trimmed: String, tag: String?, sort: SortMode)?
    @ObservationIgnored private var visibleItemsByIDCache: [String: StoredSnippet]?
    @ObservationIgnored private var itemsByIDCache: [String: StoredSnippet]?
    @ObservationIgnored private var allTagsCache: [String]?
    @ObservationIgnored private var duplicateKeywordCountsCache: [String: Int]?
    @ObservationIgnored private var firstDuplicateKeywordCache: String?
    @ObservationIgnored private var searchIndexCache: SnippetSearchIndex?
    private var exportFormatTarget: FormatPickerTarget?
    var selectedTag: String? {
        didSet { keepSelectionValid() }
    }

    enum SortMode: String, CaseIterable {
        case recent = "Recently updated"
        case title = "Title"
        case mostUsed = "Most used"
    }
    var sortMode: SortMode = .recent {
        didSet { invalidateVisibleItems(); keepSelectionValid() }
    }

    /// Tags present across the library, sorted by frequency — drives the
    /// filter chips row.
    var allTags: [String] {
        _ = items
        if let cached = allTagsCache { return cached }
        var counts: [String: Int] = [:]
        for item in items { for tag in item.tags { counts[tag, default: 0] += 1 } }
        let sorted = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        allTagsCache = sorted
        return sorted
    }

    init(store: any SnippetStore = FileSnippetStore(), localState: LocalStateStore = .shared) {
        self.store = store
        self.localState = localState
    }

    var visibleItems: [StoredSnippet] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = selectedTag
        let sort = sortMode
        let items = self.items
        if let key = visibleItemsCacheKey,
           key.trimmed == trimmed,
           key.tag == tag,
           key.sort == sort,
           let cached = visibleItemsCache {
            return cached
        }
        let filtered: [StoredSnippet]
        if trimmed.isEmpty {
            if let tag {
                filtered = items.filter { $0.tags.contains(tag) }
            } else {
                filtered = items
            }
        } else {
            let lowered = trimmed.lowercased()
            let utf8 = lowered.utf8
            if utf8.allSatisfy({ $0 > 0 && $0 < 0x80 }) {
                let index = searchIndexCache ?? {
                    let built = SnippetSearchIndex(items: items)
                    searchIndexCache = built
                    return built
                }()
                let matchedIndices = index.matchingIndices(asciiLoweredNeedle: Array(utf8))
                var matches: [StoredSnippet] = []
                matches.reserveCapacity(matchedIndices.count)
                for idx in matchedIndices {
                    let item = items[idx]
                    if let tag, item.tags.contains(tag) == false { continue }
                    matches.append(item)
                }
                filtered = matches
            } else {
                filtered = items.filter { item in
                    if let tag, item.tags.contains(tag) == false { return false }
                    return item.title.lowercased().contains(lowered)
                        || item.content.lowercased().contains(lowered)
                        || item.keyword.lowercased().contains(lowered)
                        || item.tags.joined(separator: " ").lowercased().contains(lowered)
                }
            }
        }
        let sortedItems: [StoredSnippet]
        switch sort {
        case .recent:
            sortedItems = filtered
        case .title:
            sortedItems = filtered.sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned && !$1.isPinned }
                return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
        case .mostUsed:
            sortedItems = filtered.sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned && !$1.isPinned }
                if $0.useCount != $1.useCount { return $0.useCount > $1.useCount }
                return $0.updatedAt > $1.updatedAt
            }
        }
        visibleItemsCacheKey = (trimmed, tag, sort)
        visibleItemsCache = sortedItems
        visibleItemsByIDCache = nil
        return sortedItems
    }

    private(set) var freshSnippetID: String?
    var selectedItem: StoredSnippet? {
        let visible = visibleItems
        guard let selectedID else { return visible.first }
        if visible.count == items.count {
            return item(withID: selectedID) ?? visible.first
        }
        let lookup = visibleItemsByIDCache ?? {
            var map = Dictionary<String, StoredSnippet>(minimumCapacity: visible.count)
            for item in visible { map[item.id] = item }
            visibleItemsByIDCache = map
            return map
        }()
        return lookup[selectedID] ?? visible.first
    }

    func item(withID id: String) -> StoredSnippet? {
        _ = items
        let lookup = itemsByIDCache ?? {
            var map = Dictionary<String, StoredSnippet>(minimumCapacity: items.count)
            for item in items { map[item.id] = item }
            itemsByIDCache = map
            return map
        }()
        return lookup[id]
    }

    /// The duplicated keyword to warn about: the selected snippet's when it
    /// clashes, otherwise the first clash in the library.
    var duplicateKeyword: (keyword: String, count: Int)? {
        _ = items
        let counts: [String: Int]
        let firstKeyword: String?
        if let cachedCounts = duplicateKeywordCountsCache {
            counts = cachedCounts
            firstKeyword = firstDuplicateKeywordCache
        } else {
            var built: [String: Int] = [:]
            for item in items {
                let keyword = item.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard keyword.isEmpty == false else { continue }
                built[keyword, default: 0] += 1
            }
            let duplicates = built.filter { $0.value > 1 }
            counts = duplicates
            firstKeyword = duplicates.keys.min()
            duplicateKeywordCountsCache = duplicates
            firstDuplicateKeywordCache = firstKeyword
        }
        guard counts.isEmpty == false else { return nil }
        let selected = selectedItem?.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keyword = selected.flatMap({ counts[$0] == nil ? nil : $0 }) ?? firstKeyword,
              let count = counts[keyword] else { return nil }
        return (keyword, count)
    }

    func load() {
        loadedFileStamp = Self.fileStamp(at: store.url)
        hasLoaded = true
        items = sorted(store.load())
        invalidateItemCaches()
        keepSelectionValid()
    }

    func reloadIfChanged() {
        let stamp = Self.fileStamp(at: store.url)
        if hasLoaded, (stamp != nil || store is FileSnippetStore), loadedFileStamp == stamp {
            keepSelectionValid()
            return
        }
        load()
    }

    func resetTransientState() {
        flushPendingPersistence()
        if query.isEmpty == false {
            query = ""
        }
    }

    func reset() {
        resetTransientState()
        reloadIfChanged()
    }

    func flushPendingPersistence() {
        guard persistTask != nil else { return }
        persistTask?.cancel()
        persistTask = nil
        persist()
    }

    func newSnippet() {
        query = ""
        selectedTag = nil
        let snippet = StoredSnippet(title: "Untitled Snippet")
        items.insert(snippet, at: 0)
        freshSnippetID = snippet.id
        selectedID = snippet.id
        persist()
    }

    func updateSelected(title: String, content: String, keyword: String, tags: [String]) {
        guard let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) else { return }
        var edited = items[index]
        edited.title = title.isEmpty ? "Untitled Snippet" : title
        edited.content = String(content.prefix(contentLimit))
        edited.keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.tags = tags.filter { $0.isEmpty == false }
        guard edited.title != items[index].title || edited.content != items[index].content
            || edited.keyword != items[index].keyword || edited.tags != items[index].tags else { return }
        edited.updatedAt = Date()
        items[index] = edited
        invalidateItemCaches()
        schedulePersist()
    }

    func duplicateSelected() {
        guard let selectedItem else { return }
        var copy = StoredSnippet(title: String(localized: "\(selectedItem.title) copy"), content: selectedItem.content, tags: selectedItem.tags)
        copy.keyword = ""
        items.insert(copy, at: 0)
        items = sorted(items)
        invalidateItemCaches()
        selectedID = copy.id
        persist()
    }

    func togglePinnedSelected() {
        guard let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) else { return }
        items[index].isPinned.toggle()
        items[index].updatedAt = Date()
        persist()
    }

    func removeSelected() {
        guard let selectedID else { return }
        items.removeAll { $0.id == selectedID }
        invalidateItemCaches()
        keepSelectionValid()
        persist()
    }

    func copySelected(arguments: [String: String] = [:]) {
        guard let selectedItem else { return }
        NSPasteboard.general.copy(SnippetRenderer.render(selectedItem.content, arguments: arguments).text)
        markUsed(id: selectedItem.id)
    }

    func markUsed(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].recordUse()
        invalidateItemCaches()
        schedulePersist()
    }

    func moveSelection(offset: Int) {
        let visible = visibleItems
        guard visible.isEmpty == false else { return }
        let currentIndex = selectedID.flatMap { id in visible.firstIndex { $0.id == id } } ?? 0
        let nextIndex = min(max(currentIndex + offset, 0), visible.count - 1)
        selectedID = visible[nextIndex].id
    }

    func select(id: String) {
        selectedID = id
    }

    @discardableResult
    func add(_ incoming: [StoredSnippet]) -> Int {
        flushPendingPersistence()
        reloadIfChanged()
        var added = 0
        for var snippet in incoming {
            snippet.title = snippet.title.trimmingCharacters(in: .whitespacesAndNewlines)
            snippet.content = String(snippet.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(contentLimit))
            guard snippet.title.isEmpty == false, snippet.content.isEmpty == false,
                  items.contains(where: { $0.title == snippet.title && $0.content == snippet.content }) == false else { continue }
            items.insert(snippet, at: 0)
            added += 1
        }
        guard added > 0 else { return 0 }
        items = sorted(items)
        invalidateItemCaches()
        keepSelectionValid()
        persist()
        selectedID = items.first?.id
        return added
    }

    @ObservationIgnored var onFeedback: ((ActionFeedback) -> Void)?
    @ObservationIgnored var onSaved: (() -> Void)?

    nonisolated static func importSummary(added: Int, total: Int) -> String {
        guard added > 0 else { return String(localized: "No new snippets in that file") }
        let skipped = total - added
        return skipped > 0
            ? String(localized: "Imported \(added) snippets · \(skipped) already in your library")
            : String(localized: "Imported \(added) snippets")
    }

    func importFromFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let imported = try JSONDecoder().decode([RaycastSnippetFile].self, from: data)
            let added = add(imported.map { StoredSnippet(title: $0.name, content: $0.text, keyword: $0.keyword ?? "") })
            onFeedback?(.success(Self.importSummary(added: added, total: imported.count)))
        } catch {
            persistenceError = String(localized: "Could not import snippets: \(error.localizedDescription)")
        }
    }

    func exportToFile() {
        guard items.isEmpty == false else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json, .commaSeparatedText]
        panel.nameFieldStringValue = "foundry-snippets.json"
        let formatPicker = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPicker.addItems(withTitles: ["JSON (Raycast)", "CSV"])
        formatPicker.selectItem(at: 0)
        let actionTarget = FormatPickerTarget { [weak panel] index in
            panel?.nameFieldStringValue = "foundry-snippets." + (index == 1 ? "csv" : "json")
        }
        formatPicker.target = actionTarget
        formatPicker.action = #selector(FormatPickerTarget.changed(_:))
        exportFormatTarget = actionTarget
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 32))
        formatPicker.frame = NSRect(x: 0, y: 4, width: 180, height: 24)
        accessory.addSubview(formatPicker)
        panel.accessoryView = accessory
        if let lastDirectory = localState.get(\.snippetsLastExportDirectory) {
            panel.directoryURL = URL(fileURLWithPath: lastDirectory)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        localState.set(\.snippetsLastExportDirectory, url.deletingLastPathComponent().path)
        do {
            if url.pathExtension.lowercased() == "csv" {
                try Data(csvExport().utf8).write(to: url, options: .atomic)
            } else {
                let exported = items.map { RaycastSnippetFile(name: $0.title, text: $0.content, keyword: $0.keyword.isEmpty ? nil : $0.keyword) }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(exported).write(to: url, options: .atomic)
            }
            onFeedback?(.success(String(localized: "Exported \(items.count) snippets to \(url.lastPathComponent)")))
        } catch {
            persistenceError = String(localized: "Could not export snippets: \(error.localizedDescription)")
        }
    }

    func csvExport() -> String {
        func field(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var lines = ["name,keyword,text,uses,last_used"]
        for item in items {
            let lastUsed = item.lastUsedAt.map { ISO8601DateFormatter().string(from: $0) } ?? ""
            lines.append([item.title, item.keyword, item.content, "\(item.useCount)", lastUsed].map(field).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func persist() {
        items = sorted(items)
        invalidateItemCaches()
        switch store.save(items) {
        case .success:
            loadedFileStamp = Self.fileStamp(at: store.url)
            hasLoaded = true
            persistenceError = nil
            onSaved?()
        case let .failure(error):
            persistenceError = String(localized: "Could not save snippets: \(error.localizedDescription)")
        }
    }

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self else { return }
            self.persist()
        }
    }

    private func sorted(_ items: [StoredSnippet]) -> [StoredSnippet] {
        items.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned && !$1.isPinned }
            return $0.updatedAt > $1.updatedAt
        }
    }

    private func keepSelectionValid() {
        let visible = visibleItems
        if let selectedID {
            if visible.count == items.count {
                if item(withID: selectedID) != nil { return }
            } else if visible.contains(where: { $0.id == selectedID }) {
                return
            }
        }
        selectedID = visible.first?.id
    }

    private func invalidateVisibleItems() {
        visibleItemsCache = nil
        visibleItemsCacheKey = nil
        visibleItemsByIDCache = nil
    }

    private func invalidateItemCaches() {
        invalidateVisibleItems()
        itemsByIDCache = nil
        allTagsCache = nil
        duplicateKeywordCountsCache = nil
        firstDuplicateKeywordCache = nil
        searchIndexCache = nil
    }

    private static func fileStamp(at url: URL) -> SnippetFileStamp? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return SnippetFileStamp(
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            fileSize: st.st_size,
            inode: st.st_ino
        )
    }
}

private struct SnippetFileStamp: Equatable {
    let mtimeSec: Int
    let mtimeNsec: Int
    let fileSize: Int64
    let inode: UInt64
}

private struct SnippetSearchIndex {
    let buffer: [UInt8]
    let spanEnds: [Int]

    init(items: [StoredSnippet]) {
        var estimatedBytes = 0
        for item in items {
            estimatedBytes += item.title.utf8.count + item.content.utf8.count + item.keyword.utf8.count + 16
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(estimatedBytes)
        var ends: [Int] = []
        ends.reserveCapacity(items.count)

        func appendLowercasedASCII(_ string: String) {
            for byte in string.utf8 {
                bytes.append((byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte)
            }
        }

        for item in items {
            appendLowercasedASCII(item.title)
            bytes.append(0)
            appendLowercasedASCII(item.content)
            bytes.append(0)
            appendLowercasedASCII(item.keyword)
            bytes.append(0)
            for (tagIndex, tag) in item.tags.enumerated() {
                if tagIndex > 0 { bytes.append(0x20) }
                appendLowercasedASCII(tag)
            }
            bytes.append(0)
            ends.append(bytes.count)
        }
        self.buffer = bytes
        self.spanEnds = ends
    }

    func matchingIndices(asciiLoweredNeedle needle: [UInt8]) -> [Int] {
        guard needle.isEmpty == false, buffer.isEmpty == false else { return [] }
        var indices: [Int] = []
        let totalCount = buffer.count
        let itemCount = spanEnds.count
        buffer.withUnsafeBufferPointer { haystack in
            guard let base = haystack.baseAddress else { return }
            needle.withUnsafeBufferPointer { pattern in
                guard let needleBase = pattern.baseAddress else { return }
                let needleLen = pattern.count
                var pos = 0
                var itemIndex = 0
                while pos + needleLen <= totalCount && itemIndex < itemCount {
                    guard let hit = memmem(base.advanced(by: pos), totalCount - pos, needleBase, needleLen) else {
                        break
                    }
                    let hitOffset = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    var low = itemIndex
                    var high = itemCount - 1
                    while low < high {
                        let mid = (low + high) >> 1
                        if spanEnds[mid] <= hitOffset {
                            low = mid + 1
                        } else {
                            high = mid
                        }
                    }
                    indices.append(low)
                    pos = spanEnds[low]
                    itemIndex = low + 1
                }
            }
        }
        return indices
    }
}

struct RaycastSnippetFile: Codable {
    let name: String
    let text: String
    let keyword: String?
}

private final class FormatPickerTarget: NSObject {
    private let handler: (Int) -> Void
    init(_ handler: @escaping (Int) -> Void) { self.handler = handler }
    @objc @MainActor func changed(_ sender: NSPopUpButton) { handler(sender.indexOfSelectedItem) }
}
