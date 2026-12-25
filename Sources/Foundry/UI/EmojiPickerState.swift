import AppKit
import Darwin
import Foundation
import Observation
import FoundryServices

@MainActor
@Observable
final class EmojiPickerState {
    var query = "" {
        didSet { keepSelectionValid() }
    }
    var selectedID: String?

    private(set) var recentValues: [String]

    let columns = 13
    private let localState: LocalStateStore
    private static let recentLimit = 12
    private static let suggestedValues = ["👍", "😂", "❤️", "🔥", "🎉", "✅"]

    private(set) var skinTone: String
    static let skinTones = ["", "🏻", "🏼", "🏽", "🏾", "🏿"]

    @ObservationIgnored private var cachedQueryKey: (trimmed: String, skinTone: String)?
    @ObservationIgnored private var cachedVisibleEmoji: [EmojiItem] = []
    @ObservationIgnored private var cachedResultCells: [Cell] = []
    @ObservationIgnored private var cachedResultItemsByID: [String: EmojiItem]?
    @ObservationIgnored private var cachedRecentsKey: (hasQuery: Bool, values: [String])?
    @ObservationIgnored private var cachedRecents: [EmojiItem] = []
    @ObservationIgnored private var cachedRecentCells: [Cell] = []

    init(localState: LocalStateStore = .shared) {
        self.localState = localState
        self.recentValues = localState.get(\.emojiRecents)
        let storedTone = localState.get(\.emojiSkinTone)
        self.skinTone = Self.skinTones.contains(storedTone) ? storedTone : ""
    }

    var hasRecents: Bool { recentValues.isEmpty == false }

    var recents: [EmojiItem] {
        let values = hasRecents ? recentValues : Self.suggestedValues
        return values.compactMap { Self.allEmojiByValue[$0] }
    }

    struct Cell: Identifiable, Hashable {
        let id: String
        let item: EmojiItem
    }

    var hasQuery: Bool { trimmedQuery.isEmpty == false }

    var recentCells: [Cell] {
        refreshRecentsCacheIfNeeded()
        return cachedRecentCells
    }

    var resultCells: [Cell] {
        refreshQueryCacheIfNeeded()
        return cachedResultCells
    }

    var cells: [Cell] { recentCells + resultCells }

    func recordRecent(_ value: String) {
        recentValues = Array(([value] + recentValues.filter { $0 != value }).prefix(Self.recentLimit))
        localState.set(\.emojiRecents, recentValues)
    }

    func cycleSkinTone() {
        guard let index = Self.skinTones.firstIndex(of: skinTone) else { return }
        setSkinTone(Self.skinTones[(index + 1) % Self.skinTones.count])
    }

    func setSkinTone(_ tone: String) {
        guard Self.skinTones.contains(tone) else { return }
        skinTone = tone
        localState.set(\.emojiSkinTone, skinTone)
    }

    func toneAppliedValue(_ item: EmojiItem) -> String {
        guard skinTone.isEmpty == false else { return item.value }
        let base = Self.stripTones(item.value)
        guard Self.toneableBases.contains(base) else { return item.value }
        return base + skinTone
    }

    nonisolated static func stripTones(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { (0x1F3FB ... 0x1F3FF).contains($0.value) }) else {
            return value
        }
        return String(String.UnicodeScalarView(value.unicodeScalars.filter { (0x1F3FB ... 0x1F3FF).contains($0.value) == false }))
    }

    var visibleEmoji: [EmojiItem] {
        refreshQueryCacheIfNeeded()
        return cachedVisibleEmoji
    }

    var selectedEmoji: EmojiItem? {
        let selectedID = self.selectedID
        let recents = recentCells
        let results = resultCells
        guard let selectedID else {
            return recents.first?.item ?? results.first?.item
        }
        if selectedID.hasPrefix("recent:") {
            if let hit = recents.first(where: { $0.id == selectedID }) {
                return hit.item
            }
        } else if let hit = resultItem(forCellID: selectedID) {
            return hit
        }
        return recents.first?.item ?? results.first?.item
    }

    nonisolated static func prewarmCatalog() {
        Task.detached(priority: .utility) {
            _ = searchIndex
            _ = browseCells
            _ = toneableBases
        }
    }

    func reset() {
        if query.isEmpty == false {
            query = ""
        }
        selectedID = recentCells.first?.id ?? resultCells.first?.id
    }

    func select(id: String) {
        selectedID = id
    }

    func moveSelection(offset: Int) {
        let recents = recentCells
        let results = resultCells
        let total = recents.count + results.count
        guard total > 0 else { return }
        let currentIndex: Int
        if let selectedID {
            if selectedID.hasPrefix("recent:"), let idx = recents.firstIndex(where: { $0.id == selectedID }) {
                currentIndex = idx
            } else if let idx = results.firstIndex(where: { $0.id == selectedID }) {
                currentIndex = recents.count + idx
            } else {
                currentIndex = 0
            }
        } else {
            currentIndex = 0
        }
        let nextIndex = min(max(currentIndex + offset, 0), total - 1)
        selectedID = nextIndex < recents.count ? recents[nextIndex].id : results[nextIndex - recents.count].id
    }

    func moveLeft() {
        moveSelection(offset: -1)
    }

    func moveRight() {
        moveSelection(offset: 1)
    }

    func moveUp() {
        moveRows(-1)
    }

    func moveDown() {
        moveRows(1)
    }

    private func moveRows(_ rows: Int) {
        let recents = recentCells
        let results = resultCells
        let sections = [recents, results].filter { $0.isEmpty == false }
        guard let start = sections.indices.first(where: { section in sections[section].contains { $0.id == selectedID } }),
              let index = sections[start].firstIndex(where: { $0.id == selectedID }) else {
            selectedID = sections.first?.first?.id
            return
        }
        let column = index % columns
        let lastRow = { [columns] (section: Int) in (sections[section].count - 1) / columns }
        var section = start
        var row = index / columns + rows
        if row < 0 {
            guard section > 0 else { return }
            section -= 1
            row = lastRow(section)
        } else if row > lastRow(section) {
            guard section < sections.count - 1 else {
                selectedID = sections[section].last?.id
                return
            }
            section += 1
            row = 0
        }
        selectedID = sections[section][min(row * columns + column, sections[section].count - 1)].id
    }

    func takeSelectedEmoji() -> String? {
        guard let selectedEmoji else { return nil }
        let value = toneAppliedValue(selectedEmoji)
        recordRecent(value)
        return value
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refreshRecentsCacheIfNeeded() {
        let hasQuery = self.hasQuery
        let values = self.recentValues
        if let key = cachedRecentsKey, key.hasQuery == hasQuery, key.values == values {
            return
        }
        cachedRecentsKey = (hasQuery, values)
        guard hasQuery == false else {
            cachedRecents = []
            cachedRecentCells = []
            return
        }
        let source = values.isEmpty ? Self.suggestedValues : values
        let items = source.compactMap { Self.allEmojiByValue[$0] }
        cachedRecents = items
        cachedRecentCells = items.map { Cell(id: "recent:" + $0.id, item: $0) }
    }

    private func refreshQueryCacheIfNeeded() {
        let trimmed = trimmedQuery
        let tone = skinTone
        if let key = cachedQueryKey, key.trimmed == trimmed, key.skinTone == tone {
            return
        }
        cachedQueryKey = (trimmed, tone)
        if trimmed.isEmpty {
            cachedVisibleEmoji = Self.browseEmoji
            cachedResultCells = Self.browseCells
            cachedResultItemsByID = Self.browseItemsByID
            return
        }
        let lowered = trimmed.lowercased()
        let matches = Self.filterCatalog(loweredQuery: lowered)
        cachedVisibleEmoji = matches.items
        cachedResultCells = matches.cells
        cachedResultItemsByID = nil
    }

    private func resultItem(forCellID id: String) -> EmojiItem? {
        if let map = cachedResultItemsByID {
            return map[id]
        }
        return cachedResultCells.first { $0.id == id }?.item
    }

    private func keepSelectionValid() {
        let recents = recentCells
        let results = resultCells
        if let selectedID {
            if selectedID.hasPrefix("recent:"), recents.contains(where: { $0.id == selectedID }) {
                return
            }
            if resultItem(forCellID: selectedID) != nil {
                return
            }
        }
        selectedID = recents.first?.id ?? results.first?.id
    }
}

struct EmojiItem: Identifiable, Hashable, Sendable {
    let id: String
    let value: String
    let name: String
    let keywords: [String]

    init(_ value: String, _ name: String, _ keywords: [String] = []) {
        self.id = value
        self.value = value
        self.name = name.lowercased()
        self.keywords = (keywords + name.split(separator: " ").map(String.init)).map { $0.lowercased() }
    }
}

private struct EmojiSearchIndex: Sendable {
    let buffer: [UInt8]
    let spanEnds: [Int]

    init(items: [EmojiItem]) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(items.count * 96)
        var ends: [Int] = []
        ends.reserveCapacity(items.count)
        for item in items {
            bytes.append(contentsOf: item.name.utf8)
            bytes.append(0)
            for keyword in item.keywords {
                bytes.append(contentsOf: keyword.utf8)
                bytes.append(0)
            }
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

private extension EmojiPickerState {
    nonisolated static let allEmoji: [EmojiItem] = loadEmojiCatalog() + extraSymbols

    nonisolated static let allEmojiByValue: [String: EmojiItem] = {
        var map = Dictionary<String, EmojiItem>(minimumCapacity: allEmoji.count)
        for item in allEmoji where map[item.value] == nil {
            map[item.value] = item
        }
        return map
    }()

    nonisolated static let allCells: [Cell] = allEmoji.map { Cell(id: "all:" + $0.id, item: $0) }

    nonisolated static let browseEmoji: [EmojiItem] = allEmoji.filter { stripTones($0.value) == $0.value }

    nonisolated static let browseCells: [Cell] = browseEmoji.map { Cell(id: "all:" + $0.id, item: $0) }

    nonisolated static let browseItemsByID: [String: EmojiItem] = {
        var map = Dictionary<String, EmojiItem>(minimumCapacity: browseCells.count)
        for cell in browseCells {
            map[cell.id] = cell.item
        }
        return map
    }()

    nonisolated static let searchIndex = EmojiSearchIndex(items: allEmoji)

    nonisolated static func filterCatalog(loweredQuery: String) -> (items: [EmojiItem], cells: [Cell]) {
        let utf8 = loweredQuery.utf8
        let isPureASCII = utf8.allSatisfy { $0 > 0 && $0 < 0x80 }
        if isPureASCII {
            let needle = Array(utf8)
            let matchedIndices = searchIndex.matchingIndices(asciiLoweredNeedle: needle)
            let exactValue = allEmojiByValue[loweredQuery]?.id
            var items: [EmojiItem] = []
            var cells: [Cell] = []
            items.reserveCapacity(matchedIndices.count + (exactValue == nil ? 0 : 1))
            cells.reserveCapacity(matchedIndices.count + (exactValue == nil ? 0 : 1))
            var sawExact = exactValue == nil
            for idx in matchedIndices {
                let item = allEmoji[idx]
                if item.id == exactValue { sawExact = true }
                items.append(item)
                cells.append(allCells[idx])
            }
            if !sawExact, let exactValue, let idx = allEmoji.firstIndex(where: { $0.id == exactValue }) {
                items.append(allEmoji[idx])
                cells.append(allCells[idx])
            }
            return (items, cells)
        }
        var items: [EmojiItem] = []
        var cells: [Cell] = []
        for idx in allEmoji.indices {
            let item = allEmoji[idx]
            if item.value == loweredQuery
                || item.name.contains(loweredQuery)
                || item.keywords.contains(where: { $0.contains(loweredQuery) }) {
                items.append(item)
                cells.append(allCells[idx])
            }
        }
        return (items, cells)
    }

    nonisolated static let toneableBases: Set<String> = {
        let values = Set(allEmoji.map(\.value))
        var bases = Set<String>()
        for value in values {
            let base = stripTones(value)
            if base != value, values.contains(base) { bases.insert(base) }
        }
        return bases
    }()

    nonisolated static func loadEmojiCatalog() -> [EmojiItem] {
        guard let url = Bundle.packagedResources?.url(forResource: "emoji", withExtension: "tsv") else {
            return []
        }
        let data = BestEffort.attempt("load emoji catalog") {
            try String(contentsOf: url, encoding: .utf8)
        }
        guard let data else {
            return []
        }

        return data.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard parts.count >= 2 else { return nil }
            let keywords = parts.count == 3 ? parts[2].split(separator: "|").map(String.init) : []
            return EmojiItem(parts[0], parts[1], keywords)
        }
    }

    nonisolated static let extraSymbols: [EmojiItem] = [
        EmojiItem("⌘", "command symbol", ["mac", "keyboard"]),
        EmojiItem("⌥", "option symbol", ["mac", "keyboard"]),
        EmojiItem("⇧", "shift symbol", ["mac", "keyboard"]),
        EmojiItem("⌫", "delete symbol", ["backspace", "keyboard"]),
        EmojiItem("→", "right arrow", ["arrow"]),
        EmojiItem("←", "left arrow", ["arrow"]),
        EmojiItem("↑", "up arrow", ["arrow"]),
        EmojiItem("↓", "down arrow", ["arrow"]),
        EmojiItem("•", "bullet", ["dot"]),
        EmojiItem("—", "em dash", ["dash"]),
        EmojiItem("…", "ellipsis", ["dots"])
    ]
}
