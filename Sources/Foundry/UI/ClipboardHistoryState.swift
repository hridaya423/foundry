import AppKit
import SwiftUI
import Observation
import FoundryServices

actor ClipboardHistoryPersistenceWriter {
    private let persistence: any ClipboardHistoryPersisting
    private var pendingItems: [ClipboardHistoryItem]?
    private var drainTask: Task<Void, Never>?
    private var lastErrorMessage: String?

    init(_ persistence: any ClipboardHistoryPersisting) {
        self.persistence = persistence
    }

    func schedule(_ items: [ClipboardHistoryItem]) {
        pendingItems = items
        guard drainTask == nil else { return }
        drainTask = Task { await drain() }
    }

    func flush() async -> String? {
        while let drainTask {
            await drainTask.value
        }
        return lastErrorMessage
    }

    private func drain() async {
        while let items = pendingItems {
            pendingItems = nil
            let persistence = persistence
            let message = await Task.detached(priority: .utility) {
                do {
                    try persistence.save(items)
                    return nil as String?
                } catch {
                    return error.localizedDescription
                }
            }.value
            lastErrorMessage = message
        }
        drainTask = nil
    }
}

@MainActor
@Observable
final class ClipboardHistoryState {
    enum KindFilter: String, CaseIterable, Identifiable {
        case all = "All", text = "Text", images = "Images", files = "Files", links = "Links"
        var id: String { rawValue }

        func matches(_ item: ClipboardHistoryItem) -> Bool {
            switch (self, item.payload) {
            case (.all, _), (.images, .image), (.files, .files): true
            case let (.text, .text(value)): ClipboardHistoryItem.isLink(value) == false
            case let (.links, .text(value)): ClipboardHistoryItem.isLink(value)
            default: false
            }
        }
    }

    var query = "" { didSet { keepSelectionValid() } }
    var kindFilter = KindFilter.all { didSet { invalidateVisibleItems(); keepSelectionValid() } }
    private(set) var items: [ClipboardHistoryItem] = []
    private(set) var kindCounts: [KindFilter: Int] = [:]
    var selectedID: String?
    private(set) var isPaused = false
    private(set) var error: Error?
    private(set) var policy: ClipboardHistoryPolicy
    private(set) var excludedBundleIdentifiers: [String] = []
    private let pasteboard: PasteboardClient
    private let persistence: (any ClipboardHistoryPersisting)?
    private let persistenceWriter: ClipboardHistoryPersistenceWriter?
    private let hydratedImageCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 8
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private var timer: Timer?
    private var lastChangeCount: Int
    private var persistenceTask: Task<Void, Never>?
    private var visibleItemsCache: [ClipboardHistoryItem]?
    private var visibleItemsCacheQuery = ""
    var isMonitoring: Bool { timer != nil }

    init(pasteboard: PasteboardClient = SystemPasteboardClient(), persistence: (any ClipboardHistoryPersisting)? = ClipboardHistoryStore(),
        configuration: ClipboardConfig = .default) {
        self.pasteboard = pasteboard; self.persistence = persistence; persistenceWriter = persistence.map(
            ClipboardHistoryPersistenceWriter.init); lastChangeCount = pasteboard.changeCount
        self.policy = Self.policy(for: configuration)
        self.isPaused = configuration.isPaused
        self.excludedBundleIdentifiers = configuration.excludedBundleIdentifiers
        if let persistence { do { items = policy.bounded(try persistence.load()) } catch { self.error = error } }
        recomputeKindCounts()
    }
    var visibleItems: [ClipboardHistoryItem] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedQuery == visibleItemsCacheQuery, let visibleItemsCache { return visibleItemsCache }
        let matcher = normalizedQuery.isEmpty ? nil : QueryMatcher(normalizedQuery: normalizedQuery)
        var pinned: [ClipboardHistoryItem] = []
        var unpinned: [ClipboardHistoryItem] = []
        if matcher == nil, kindFilter == .all { unpinned.reserveCapacity(items.count) }
        for item in items {
            guard kindFilter.matches(item) else { continue }
            if let matcher {
                let matched: Bool
                switch item.payload {
                case let .text(value):
                    matched = matcher.matches(value) || (item.sourceBundleIdentifier.map(matcher.matches) ?? false)
                case .files, .image:
                    matched = matcher.matches(item.title) || matcher.matches(item.subtitle)
                        || (item.sourceBundleIdentifier.map(matcher.matches) ?? false)
                }
                guard matched else { continue }
            }
            if item.isPinned {
                pinned.append(item)
            } else {
                unpinned.append(item)
            }
        }
        let visibleItems: [ClipboardHistoryItem]
        if pinned.isEmpty {
            visibleItems = unpinned
        } else if unpinned.isEmpty {
            visibleItems = pinned
        } else {
            pinned.append(contentsOf: unpinned)
            visibleItems = pinned
        }
        visibleItemsCacheQuery = normalizedQuery
        visibleItemsCache = visibleItems
        return visibleItems
    }
    var countLabel: String {
        let shown = visibleItems.count
        return shown == items.count
            ? String(localized: "\(items.count) items")
            : String(localized: "\(shown) of \(items.count) items")
    }
    private var selectedRawItem: ClipboardHistoryItem? {
        visibleItems.first(where: { $0.id == selectedID }) ?? visibleItems.first
    }
    var selectedItem: ClipboardHistoryItem? {
        selectedRawItem.map(hydrated)
    }

    /// Loads image bytes for lazily-loaded rows on demand into a bounded
    /// cache instead of mutating `items` permanently.
    private func hydrated(_ item: ClipboardHistoryItem) -> ClipboardHistoryItem {
        guard case let .image(data) = item.payload, data.isEmpty else { return item }
        let key = item.signature as NSString
        if let cached = hydratedImageCache.object(forKey: key) {
            var copy = item
            copy.payload = .image(cached as Data)
            return copy
        }
        guard let loaded = BestEffort.attempt("hydrate clipboard image", {
            try persistence?.imageData(signature: item.signature) ?? nil
        }) ?? nil, loaded.isEmpty == false else { return item }
        hydratedImageCache.setObject(loaded as NSData, forKey: key, cost: loaded.count)
        var copy = item
        copy.payload = .image(loaded)
        return copy
    }

    func releaseTransientCaches() {
        hydratedImageCache.removeAllObjects()
        ClipboardImagePreview.releaseCachedImages()
    }

    /// Item payload by id, hydrating lazily-loaded images. Action paths
    /// (paste, OCR, barcode) must go through this rather than `items`.
    func resolvedPayload(for id: String) -> ClipboardPayload? {
        items.first(where: { $0.id == id }).map(hydrated)?.payload
    }
    nonisolated static func pollInterval(secondsSinceInput: TimeInterval) -> TimeInterval { secondsSinceInput < 60 ? 0.7 : 5 }
    /// Polling runs only while the panel is open — copies made while it's
    /// closed are caught by the `captureIfChanged()` on open, and the
    /// pasteboard only ever holds the latest item anyway. That removes the
    /// launcher's biggest idle CPU cost: a runloop wake every 0.7 s forever.
    func start() {
        guard timer == nil else { return }
        captureIfChanged()
        timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] timer in
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            let interval = Self.pollInterval(secondsSinceInput: idle)
            if interval > timer.timeInterval { timer.fireDate = Date(timeIntervalSinceNow: interval) }
            Task { @MainActor in self?.captureIfChanged() }
        }
        timer?.tolerance = 0.2
    }
    func stop() { timer?.invalidate(); timer = nil }
    func reset() {
        query = ""
        releaseTransientCaches()
        selectedID = visibleItems.first?.id
    }
    func select(id: String) { selectedID = id }
    func moveSelection(offset: Int) {
        guard !visibleItems.isEmpty else { return }
        let index = selectedID.flatMap { id in visibleItems.firstIndex { $0.id == id } } ?? 0
        selectedID = visibleItems[min(max(index + offset, 0), visibleItems.count - 1)].id
    }
    func copySelected() { if let item = selectedItem { copy(item) } }
    func copy(_ item: ClipboardHistoryItem) { pasteboard.write(hydrated(item).payload); lastChangeCount = pasteboard.changeCount }

    var canMergeSelectedWithPrevious: Bool { mergePair != nil }

    private var mergePair: (previous: String, current: String)? {
        guard let id = selectedRawItem?.id, let index = items.firstIndex(where: { $0.id == id }), index > 0,
              case let .text(current) = items[index].payload,
              case let .text(previous) = items[index - 1].payload else { return nil }
        return (previous, current)
    }

    /// Copies the next newer history entry followed by the selected text.
    @discardableResult
    func copyMergedWithPreviousSelected() -> Bool {
        guard let pair = mergePair else { return false }
        pasteboard.write(.text(pair.previous + "\n\n" + pair.current))
        lastChangeCount = pasteboard.changeCount
        return true
    }
    func togglePinSelected() {
        guard let id = selectedRawItem?.id, let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned.toggle()
        persist()
    }
    func removeSelected() {
        guard let item = selectedRawItem else { return }
        items.removeAll { $0.id == item.id }
        hydratedImageCache.removeObject(forKey: item.signature as NSString)
        recomputeKindCounts()
        persist()
        keepSelectionValid()
    }
    func clear() {
        items.removeAll()
        hydratedImageCache.removeAllObjects()
        recomputeKindCounts()
        persist()
        selectedID = nil
    }
    func itemsRemoved(maxItems: Int, maxBytes: Int, maxAgeDays: Int) -> Int {
        var candidate = policy
        candidate.maxItems = maxItems
        candidate.maxBytes = maxBytes
        candidate.maxAge = TimeInterval(maxAgeDays) * 86_400
        return items.count - candidate.bounded(items).count
    }
    func updatePolicy(maxItems: Int, maxBytes: Int, maxAgeDays: Int) {
        policy = ClipboardHistoryPolicy(
            maxItems: maxItems,
            maxBytes: maxBytes,
            maxAge: TimeInterval(maxAgeDays) * 86_400
        )
        items = policy.bounded(items)
        recomputeKindCounts()
        persist()
        keepSelectionValid()
    }
    func updateConfiguration(_ configuration: ClipboardConfig) {
        isPaused = configuration.isPaused
        excludedBundleIdentifiers = configuration.excludedBundleIdentifiers
        updatePolicy(
            maxItems: configuration.maxItems,
            maxBytes: configuration.maxBytes,
            maxAgeDays: configuration.maxAgeDays
        )
    }

    static func policy(for configuration: ClipboardConfig) -> ClipboardHistoryPolicy {
        ClipboardHistoryPolicy(maxItems: configuration.maxItems, maxBytes: configuration.maxBytes, maxAge: TimeInterval(configuration.maxAgeDays) * 86_400)
    }
    func addSelectedFiles(to fileShelf: FileShelfState) { if let urls = selectedItem?.payload, case .files(let urls) = urls { fileShelf.add(urls: urls) } }
    func captureIfChanged() { guard pasteboard.changeCount
        != lastChangeCount else { return }; lastChangeCount = pasteboard.changeCount; captureCurrentPasteboard() }
    func waitForPersistenceForTesting() async { await persistenceTask?.value }
    func shutdown() async {
        stop()
        await persistenceTask?.value
        guard let message = await persistenceWriter?.flush() else { return }
        error = NSError(domain: "ClipboardHistoryPersistence", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private func captureCurrentPasteboard() {
        guard !isPaused, let snapshot = pasteboard.snapshot() else { return }
        guard excludedBundleIdentifiers.contains(snapshot.sourceBundleIdentifier ?? "") == false else { return }
        let hostile = snapshot.types.map(\.rawValue).contains { value in
            let lower = value.lowercased()
            return lower.contains("concealed") || lower.contains("transient")
                || lower.contains("autogenerated") || lower.contains("password")
                || lower.contains("foundry")
        }
        if hostile || snapshot.sourceBundleIdentifier?.lowercased().contains("password") == true { return }
        var item: ClipboardHistoryItem
        switch snapshot.payload {
        case .text(let value):
            guard value.utf8.count <= policy.maxTextBytes, ClipboardHistoryPolicy.looksLikeSecret(value) == false else { return }
            item = ClipboardHistoryItem(payload: .text(value), sourceBundleIdentifier: snapshot.sourceBundleIdentifier)
        case .image(let data):
            guard data.count <= policy.maxImageBytes else { return }
            item = ClipboardHistoryItem(payload: .image(data), sourceBundleIdentifier: snapshot.sourceBundleIdentifier)
        case .files:
            item = ClipboardHistoryItem(payload: snapshot.payload, sourceBundleIdentifier: snapshot.sourceBundleIdentifier)
        }
        if let duplicate = items.first(where: { $0.isPinned && $0.signature == item.signature }) {
            item.isPinned = true
            if selectedID == duplicate.id { selectedID = item.id }
        }
        items = policy.bounded([item] + items)
        recomputeKindCounts()
        persist()
        keepSelectionValid()
    }
    private func persist() {
        invalidateVisibleItems()
        guard let persistenceWriter else { return }
        let snapshot = items
        let offloadsImages = persistence is ClipboardHistoryStore
        persistenceTask = Task { [weak self, persistenceWriter] in
            await persistenceWriter.schedule(snapshot)
            let message = await persistenceWriter.flush()
            guard let self else { return }
            if let message {
                self.error = NSError(domain: "ClipboardHistoryPersistence", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
                return
            }
            if offloadsImages { self.unloadPersistedInlineImages(savedIDs: Set(snapshot.map(\.id))) }
        }
    }
    private func unloadPersistedInlineImages(savedIDs: Set<String>) {
        var changed = false
        for index in items.indices where savedIDs.contains(items[index].id) {
            if case let .image(data) = items[index].payload, !data.isEmpty {
                let item = items[index]
                hydratedImageCache.setObject(data as NSData, forKey: item.signature as NSString, cost: data.count)
                items[index].storedByteCount = data.count
                items[index].payload = .image(Data())
                changed = true
            }
        }
        if changed { invalidateVisibleItems() }
    }
    private func recomputeKindCounts() {
        var text = 0, images = 0, files = 0, links = 0
        for item in items {
            switch item.payload {
            case let .text(value):
                if ClipboardHistoryItem.isLink(value) { links += 1 } else { text += 1 }
            case .image:
                images += 1
            case .files:
                files += 1
            }
        }
        kindCounts = [.all: items.count, .text: text, .images: images, .files: files, .links: links]
    }
    private func keepSelectionValid() { if selectedID == nil || !visibleItems.contains(where: { $0.id == selectedID }) { selectedID = visibleItems.first?.id } }
    private func invalidateVisibleItems() { visibleItemsCache = nil }
}

private struct QueryMatcher {
    let query: String
    let asciiNeedle: [UInt8]?
    let shiftTable: [Int]

    init(normalizedQuery: String) {
        self.query = normalizedQuery
        if normalizedQuery.utf8.allSatisfy({ $0 < 0x80 }) {
            let bytes = Array(normalizedQuery.utf8)
            self.asciiNeedle = bytes
            let m = bytes.count
            if m >= 2 {
                var table = [Int](repeating: m, count: 256)
                for k in 0..<(m - 1) {
                    let b = bytes[k]
                    let step = m - 1 - k
                    table[Int(b)] = step
                    if b >= 0x61 && b <= 0x7A {
                        table[Int(b - 0x20)] = step
                    }
                }
                self.shiftTable = table
            } else {
                self.shiftTable = []
            }
        } else {
            self.asciiNeedle = nil
            self.shiftTable = []
        }
    }

    func matches(_ haystack: String) -> Bool {
        guard let needle = asciiNeedle else {
            return haystack.localizedCaseInsensitiveContains(query)
        }
        let m = needle.count
        guard m > 0 else { return true }
        let matched: Bool? = haystack.utf8.withContiguousStorageIfAvailable { buf in
            let n = buf.count
            guard m <= n else { return false }
            if m == 1 {
                let target = needle[0]
                let isLetter = target >= 0x61 && target <= 0x7A
                let upper = isLetter ? target - 0x20 : target
                for i in 0..<n {
                    let b = buf[i]
                    if b == target || b == upper { return true }
                }
                return false
            }
            let lastIdx = m - 1
            let lastNeedle = needle[lastIdx]
            let limit = n - m
            var i = 0
            while i <= limit {
                let b = buf[i + lastIdx]
                let folded = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if folded == lastNeedle {
                    var k = lastIdx - 1
                    while k >= 0 {
                        let c = buf[i + k]
                        let cf = (c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c
                        if cf != needle[k] { break }
                        k -= 1
                    }
                    if k < 0 { return true }
                }
                i += shiftTable[Int(b)]
            }
            return false
        }
        return matched ?? haystack.localizedCaseInsensitiveContains(query)
    }
}
