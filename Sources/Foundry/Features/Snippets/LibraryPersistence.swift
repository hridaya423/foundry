import Darwin
import Foundation
import FoundryServices

struct StoredSnippet: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var content: String
    var keyword: String
    var tags: [String]
    var isPinned: Bool
    var updatedAt: Date
    var useCount: Int
    var lastUsedAt: Date?

    init(id: String = UUID().uuidString, title: String = "", content: String = "", keyword: String = "", tags: [String] = [], isPinned: Bool = false,
        updatedAt: Date = Date(), useCount: Int = 0, lastUsedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.content = content
        self.keyword = keyword
        self.tags = tags
        self.isPinned = isPinned
        self.updatedAt = updatedAt
        self.useCount = useCount
        self.lastUsedAt = lastUsedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        content = try container.decode(String.self, forKey: .content)
        keyword = try container.decodeIfPresent(String.self, forKey: .keyword) ?? ""
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
    }

    mutating func recordUse() {
        useCount += 1
        lastUsedAt = Date()
    }
}

protocol SnippetStore: Sendable {
    var url: URL { get }
    func load() -> [StoredSnippet]
    @discardableResult
    func save(_ snippets: [StoredSnippet]) -> Result<Void, Error>
    @discardableResult
    func recordUse(snippetID: String) -> Result<Void, Error>
}

extension SnippetStore {
    @discardableResult
    func recordUse(snippetID: String) -> Result<Void, Error> {
        var snippets = load()
        guard let index = snippets.firstIndex(where: { $0.id == snippetID }) else { return .success(()) }
        snippets[index].recordUse()
        return save(snippets)
    }
}

final class FileSnippetStore: SnippetStore, @unchecked Sendable {
    static let sidecarCompactionThreshold: off_t = 65_536

    let url: URL
    let usageSidecarURL: URL
    private let lock = NSLock()
    private var baseStat: FileStatSignature?
    private var sidecarStat: FileStatSignature?
    private var baseSnippets: [StoredSnippet] = []
    private var mergedSnippets: [StoredSnippet] = []
    private var idToIndex: [String: Int] = [:]
    private var hasLoadedBase = false

    init(url: URL = ConfigService.configURL.deletingLastPathComponent().appendingPathComponent("snippets.json")) {
        self.url = url
        let stem = url.pathExtension.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        self.usageSidecarURL = url.deletingLastPathComponent().appendingPathComponent("\(stem).usage.jsonl")
    }

    func load() -> [StoredSnippet] {
        lock.withLock { loadLocked() }
    }

    @discardableResult
    func save(_ snippets: [StoredSnippet]) -> Result<Void, Error> {
        lock.withLock { saveLocked(snippets) }
    }

    @discardableResult
    func recordUse(snippetID: String) -> Result<Void, Error> {
        lock.withLock { recordUseLocked(snippetID: snippetID) }
    }

    private func loadLocked() -> [StoredSnippet] {
        guard let currentBaseStat = FileStatSignature.read(path: url.path) else {
            resetCacheLocked()
            return []
        }
        let currentSidecarStat = FileStatSignature.read(path: usageSidecarURL.path)
        if hasLoadedBase && baseStat == currentBaseStat && sidecarStat == currentSidecarStat {
            return mergedSnippets
        }

        if !hasLoadedBase || baseStat != currentBaseStat {
            guard let decoded = BestEffort.attempt("load snippets", {
                try JSONDecoder().decode([StoredSnippet].self, from: Data(contentsOf: url))
            }) else {
                BestEffort.attempt("set aside unreadable snippets") {
                    try FileManager.default.setAside(url, label: "corrupt", moving: true)
                }
                try? FileManager.default.removeItem(at: usageSidecarURL)
                resetCacheLocked()
                return []
            }
            baseSnippets = decoded
            baseStat = currentBaseStat
            hasLoadedBase = true
            rebuildIndexLocked(for: decoded)
        }

        if let currentSidecarStat {
            let result = applySidecar(at: usageSidecarURL, baseTag: currentBaseStat.tag, onto: baseSnippets)
            mergedSnippets = result.snippets
            if result.stale {
                try? FileManager.default.removeItem(at: usageSidecarURL)
                sidecarStat = nil
            } else {
                sidecarStat = currentSidecarStat
            }
        } else {
            mergedSnippets = baseSnippets
            sidecarStat = nil
        }
        return mergedSnippets
    }

    private func saveLocked(_ snippets: [StoredSnippet]) -> Result<Void, Error> {
        if hasLoadedBase,
           let cachedBaseStat = baseStat,
           FileStatSignature.read(path: url.path) == cachedBaseStat {
            let currentSidecarStat = FileStatSignature.read(path: usageSidecarURL.path)
            if currentSidecarStat != sidecarStat {
                if let currentSidecarStat {
                    let applied = applySidecar(at: usageSidecarURL, baseTag: cachedBaseStat.tag, onto: baseSnippets)
                    mergedSnippets = applied.snippets
                    sidecarStat = applied.stale ? nil : currentSidecarStat
                } else {
                    mergedSnippets = baseSnippets
                    sidecarStat = nil
                }
            }

            if let usageDeltas = Self.usageOnlyDeltas(from: mergedSnippets, to: snippets) {
                if usageDeltas.isEmpty {
                    return .success(())
                }
                let lines = usageDeltas.map { index in
                    Self.formatUsageLine(
                        id: snippets[index].id,
                        useCount: snippets[index].useCount,
                        lastUsedAt: snippets[index].lastUsedAt,
                        baseTag: cachedBaseStat.tag
                    )
                }.joined()
                if appendSidecarBytes(lines) {
                    for index in usageDeltas {
                        mergedSnippets[index].useCount = snippets[index].useCount
                        mergedSnippets[index].lastUsedAt = snippets[index].lastUsedAt
                    }
                    let nextSidecarStat = FileStatSignature.read(path: usageSidecarURL.path)
                    if let nextSidecarStat, nextSidecarStat.size > Self.sidecarCompactionThreshold {
                        return writeFullLocked(mergedSnippets)
                    }
                    sidecarStat = nextSidecarStat
                    return .success(())
                }
            }
        }

        return writeFullLocked(snippets)
    }

    private func recordUseLocked(snippetID: String) -> Result<Void, Error> {
        _ = loadLocked()
        guard let index = idToIndex[snippetID], let currentBaseStat = baseStat else {
            return .success(())
        }
        mergedSnippets[index].recordUse()
        let updated = mergedSnippets[index]
        let line = Self.formatUsageLine(
            id: updated.id,
            useCount: updated.useCount,
            lastUsedAt: updated.lastUsedAt,
            baseTag: currentBaseStat.tag
        )
        if appendSidecarBytes(line) {
            let nextSidecarStat = FileStatSignature.read(path: usageSidecarURL.path)
            if let nextSidecarStat, nextSidecarStat.size > Self.sidecarCompactionThreshold {
                return writeFullLocked(mergedSnippets)
            }
            sidecarStat = nextSidecarStat
            return .success(())
        }
        return writeFullLocked(mergedSnippets)
    }

    private func writeFullLocked(_ snippets: [StoredSnippet]) -> Result<Void, Error> {
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snippets)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.removeItem(at: usageSidecarURL)
            baseStat = FileStatSignature.read(path: url.path)
            sidecarStat = nil
            baseSnippets = snippets
            mergedSnippets = snippets
            rebuildIndexLocked(for: snippets)
            hasLoadedBase = true
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private func resetCacheLocked() {
        baseStat = nil
        sidecarStat = nil
        baseSnippets = []
        mergedSnippets = []
        idToIndex = [:]
        hasLoadedBase = false
    }

    private func rebuildIndexLocked(for snippets: [StoredSnippet]) {
        idToIndex.removeAll(keepingCapacity: true)
        idToIndex.reserveCapacity(snippets.count)
        for (index, snippet) in snippets.enumerated() where idToIndex[snippet.id] == nil {
            idToIndex[snippet.id] = index
        }
    }

    private func applySidecar(at sidecarURL: URL, baseTag: String, onto base: [StoredSnippet]) -> (snippets: [StoredSnippet], stale: Bool) {
        guard let data = try? Data(contentsOf: sidecarURL), data.isEmpty == false else {
            return (base, false)
        }
        var merged = base
        let decoder = JSONDecoder()
        var sawValidRecord = false
        var matchedBase = false

        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
            let slice = data[lineStart..<lineEnd]
            lineStart = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex
            guard slice.isEmpty == false,
                  let record = try? decoder.decode(UsageRecord.self, from: slice) else { continue }
            sawValidRecord = true
            guard record.b == baseTag else { continue }
            matchedBase = true
            if let index = idToIndex[record.id] {
                merged[index].useCount = record.c
                merged[index].lastUsedAt = record.t.map { Date(timeIntervalSinceReferenceDate: $0) }
            }
        }
        return (merged, sawValidRecord && !matchedBase)
    }

    private func appendSidecarBytes(_ text: String) -> Bool {
        let fd = Darwin.open(usageSidecarURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return text.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            Self.writeAll(fd: fd, base: buffer.baseAddress, count: buffer.count)
        } ?? {
            let bytes = Array(text.utf8)
            return bytes.withUnsafeBufferPointer { buffer in
                Self.writeAll(fd: fd, base: buffer.baseAddress, count: buffer.count)
            }
        }()
    }

    private static func writeAll(fd: Int32, base: UnsafePointer<UInt8>?, count: Int) -> Bool {
        guard let base, count > 0 else { return count == 0 }
        var written = 0
        while written < count {
            let n = Darwin.write(fd, base.advanced(by: written), count - written)
            if n > 0 {
                written += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func usageOnlyDeltas(from current: [StoredSnippet], to next: [StoredSnippet]) -> [Int]? {
        guard current.count == next.count else { return nil }
        var changed: [Int] = []
        for index in 0..<current.count {
            let lhs = current[index]
            let rhs = next[index]
            guard lhs.id == rhs.id,
                  lhs.title == rhs.title,
                  lhs.content == rhs.content,
                  lhs.keyword == rhs.keyword,
                  lhs.tags == rhs.tags,
                  lhs.isPinned == rhs.isPinned,
                  lhs.updatedAt == rhs.updatedAt else {
                return nil
            }
            if lhs.useCount != rhs.useCount || lhs.lastUsedAt != rhs.lastUsedAt {
                changed.append(index)
            }
        }
        return changed
    }

    private static func formatUsageLine(id: String, useCount: Int, lastUsedAt: Date?, baseTag: String) -> String {
        var out = "{\"id\":\""
        out.reserveCapacity(id.count + baseTag.count + 48)
        appendJSONEscaped(id, to: &out)
        out.append("\",\"c\":")
        out.append(String(useCount))
        if let lastUsedAt {
            out.append(",\"t\":")
            out.append(String(lastUsedAt.timeIntervalSinceReferenceDate))
        }
        out.append(",\"b\":\"")
        out.append(baseTag)
        out.append("\"}\n")
        return out
    }

    private static func appendJSONEscaped(_ value: String, to out: inout String) {
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00..<0x20:
                out.append(String(format: "\\u%04x", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
    }

    private struct UsageRecord: Decodable {
        let id: String
        let c: Int
        let t: Double?
        let b: String
    }

    private struct FileStatSignature: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        var tag: String {
            "\(inode):\(size):\(mtimeSec):\(mtimeNsec)"
        }

        static func read(path: String) -> FileStatSignature? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return FileStatSignature(
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec
            )
        }
    }
}
