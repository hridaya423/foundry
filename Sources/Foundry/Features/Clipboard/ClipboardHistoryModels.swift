import Foundation
import CryptoKit

enum ClipboardPayload: Codable, Hashable {
    case text(String)
    case files([URL])
    case image(Data)

    private enum CodingKeys: String, CodingKey { case kind, text, files, image }
    private enum Kind: String, Codable { case text, files, image }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .text: self = .text(try c.decode(String.self, forKey: .text))
        case .files: self = .files(try c.decode([URL].self, forKey: .files))
        case .image: self = .image(try c.decode(Data.self, forKey: .image))
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let value): try c.encode(Kind.text, forKey: .kind); try c.encode(value, forKey: .text)
        case .files(let value): try c.encode(Kind.files, forKey: .kind); try c.encode(value, forKey: .files)
        case .image(let value): try c.encode(Kind.image, forKey: .kind); try c.encode(value, forKey: .image)
        }
    }
    var byteCount: Int { switch self { case .text(let v): v.utf8.count; case .files(let v): v.reduce(0) { $0 + $1.path.utf8.count }; case .image(
        let v): v.count } }
    var signature: String {
        let bytes: Data
        switch self { case .text(let v): bytes = Data(v.utf8); case .files(let v): bytes = Data(v.map(\.path).joined(
            separator: "\0").utf8); case .image(let v): bytes = v }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct ClipboardHistoryItem: Identifiable, Codable, Hashable {
    let id: String
    let createdAt: Date
    var payload: ClipboardPayload
    let signature: String
    var isPinned: Bool
    let sourceBundleIdentifier: String?
    /// Size of an image whose bytes stay on disk until it is shown.
    var storedByteCount: Int?
    init(id: String = UUID().uuidString, payload: ClipboardPayload, createdAt: Date = Date(), sourceBundleIdentifier: String? = nil,
        isPinned: Bool = false, signature: String? = nil, storedByteCount: Int? = nil) {
        self.id = id; self.createdAt = createdAt; self.payload = payload; self.signature = signature ?? payload.signature;
            self.sourceBundleIdentifier = sourceBundleIdentifier; self.isPinned = isPinned; self.storedByteCount = storedByteCount
    }
    var memoryCost: Int { max(payload.byteCount, storedByteCount ?? 0) }
    static func isLink(_ text: String) -> Bool {
        let utf8 = text.utf8
        var start = utf8.startIndex
        let utf8End = utf8.endIndex
        while start < utf8End {
            let byte = utf8[start]
            if byte < 0x80 {
                if isASCIIWhitespace(byte) {
                    utf8.formIndex(after: &start)
                    continue
                }
                break
            }
            guard text[start].isWhitespace else { break }
            start = text.index(after: start)
        }
        let remaining = utf8.distance(from: start, to: utf8End)
        guard remaining >= 8 else { return false }
        guard hasHTTPPrefix(utf8, at: start) else { return false }
        var end = utf8End
        while end > start {
            let prev = utf8.index(before: end)
            let byte = utf8[prev]
            if byte < 0x80 {
                if isASCIIWhitespace(byte) {
                    end = prev
                    continue
                }
                break
            }
            let charStart = text.index(before: end)
            guard text[charStart].isWhitespace else { break }
            end = charStart
        }
        var cursor = start
        var hasNonASCII = false
        while cursor < end {
            let byte = utf8[cursor]
            if byte < 0x80 {
                if isASCIIWhitespace(byte) { return false }
            } else {
                hasNonASCII = true
            }
            utf8.formIndex(after: &cursor)
        }
        let slice = text[start..<end]
        if hasNonASCII, slice.contains(where: \.isWhitespace) { return false }
        guard let url = URL(string: String(slice)) else { return false }
        return url.host != nil
    }
    var title: String {
        switch payload {
        case .text(let value):
            return Self.firstLineTitle(of: value)
        case .files(let urls):
            return urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files"
        case .image:
            return "Image"
        }
    }
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }
    private static func hasHTTPPrefix(_ utf8: String.UTF8View, at start: String.Index) -> Bool {
        var idx = start
        @inline(__always) func next() -> UInt8 {
            let byte = utf8[idx]
            utf8.formIndex(after: &idx)
            return byte
        }
        guard (next() | 0x20) == 0x68, (next() | 0x20) == 0x74,
              (next() | 0x20) == 0x74, (next() | 0x20) == 0x70 else { return false }
        var byte = next()
        if (byte | 0x20) == 0x73 {
            guard idx < utf8.endIndex else { return false }
            byte = next()
        }
        guard byte == 0x3A else { return false }
        guard idx < utf8.endIndex, next() == 0x2F else { return false }
        guard idx < utf8.endIndex, next() == 0x2F else { return false }
        return idx < utf8.endIndex
    }
    private static func firstLineTitle(of value: String) -> String {
        let utf8 = value.utf8
        let maxBytes = 1024
        var idx = utf8.startIndex
        let end = utf8.endIndex
        var scanned = 0
        var hasVisibleASCII = false
        var hasNonASCII = false
        while idx < end, scanned < maxBytes {
            let byte = utf8[idx]
            if byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C { break }
            if byte == 0xC2 {
                let nextIdx = utf8.index(after: idx)
                if nextIdx < end, utf8[nextIdx] == 0x85 { break }
                hasNonASCII = true
            } else if byte == 0xE2 {
                let n1 = utf8.index(after: idx)
                if n1 < end, utf8[n1] == 0x80 {
                    let n2 = utf8.index(after: n1)
                    if n2 < end, utf8[n2] == 0xA8 || utf8[n2] == 0xA9 { break }
                }
                hasNonASCII = true
            } else if byte >= 0x80 {
                hasNonASCII = true
            } else if byte != 0x20 && byte != 0x09 {
                hasVisibleASCII = true
            }
            utf8.formIndex(after: &idx)
            scanned += 1
        }
        while idx > utf8.startIndex, idx < end, (utf8[idx] & 0xC0) == 0x80 {
            utf8.formIndex(before: &idx)
        }
        guard idx > utf8.startIndex else { return "Text" }
        if hasVisibleASCII { return String(value[value.startIndex..<idx]) }
        if !hasNonASCII { return "Text" }
        let slice = value[value.startIndex..<idx]
        return slice.contains { !$0.isWhitespace } ? String(slice) : "Text"
    }
    var subtitle: String {
        switch payload {
        case .text(let value):
            return "\(value.count) chars"
        case .files(let urls):
            return urls.first?.deletingLastPathComponent().path ?? "Files"
        case .image(let data):
            return memoryCost == 0 ? "Image" : ByteCountFormatter.string(fromByteCount: Int64(max(data.count, memoryCost)), countStyle: .file)
        }
    }
    var kindLabel: String { switch payload { case .text(let v): Self.isLink(v) ? "Link" : "Text"; case .files: "Files"; case .image: "Image" } }
    var systemImage: String { switch payload { case .text(let v): Self.isLink(v) ? "link" : "doc.text"; case .files: "doc.on.doc"; case .image: "photo" } }
    var timeLabel: String { timeLabel(relativeTo: Date()) }
    func timeLabel(relativeTo now: Date) -> String {
        let seconds = max(Int(now.timeIntervalSince(createdAt)), 0)
        if seconds < 60 { return "now" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3_600)h" }
        return "\(seconds / 86_400)d"
    }
}

struct ClipboardHistoryPolicy: Equatable {
    var maxItems: Int = 1_000
    var maxBytes: Int = 1_024 * 1_024 * 1_024
    var maxTextBytes: Int = 2 * 1024 * 1024
    var maxImageBytes: Int = 4 * 1024 * 1024
    var maxAge: TimeInterval = 90 * 86_400

    static func looksLikeSecret(_ text: String) -> Bool {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let byte = utf8[start]
            if byte < 0x80 {
                if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    utf8.formIndex(after: &start)
                    continue
                }
                break
            }
            guard text[start].isWhitespace else { break }
            start = text.index(after: start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            let byte = utf8[prev]
            if byte < 0x80 {
                if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    end = prev
                    continue
                }
                break
            }
            let charStart = text.index(before: end)
            guard text[charStart].isWhitespace else { break }
            end = charStart
        }
        let byteCount = utf8.distance(from: start, to: end)
        guard byteCount >= 20, byteCount <= 512 else { return false }
        let first = utf8[start]
        guard first == 0x73 || first == 0x67 || first == 0x78 || first == 0x41 || first == 0x65 else { return false }
        var cursor = start
        while cursor < end {
            let byte = utf8[cursor]
            guard byte > 0x20 && byte < 0x7F else { return false }
            utf8.formIndex(after: &cursor)
        }
        let candidate = String(text[start..<end])
        return secretRegex.firstMatch(in: candidate, range: NSRange(location: 0, length: byteCount)) != nil
    }

    private static let secretPattern = "^(" + [
        #"sk-[A-Za-z0-9_-]{20,}"#,
        #"gh[pousr]_[A-Za-z0-9]{30,}"#,
        #"github_pat_[A-Za-z0-9_]{30,}"#,
        #"xox[abposr]-[A-Za-z0-9-]{10,}"#,
        #"AKIA[0-9A-Z]{16}"#,
        #"AIza[0-9A-Za-z_-]{35}"#,
        #"glpat-[A-Za-z0-9_-]{20,}"#,
        #"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#
    ].joined(separator: "|") + ")$"

    private static let secretRegex: NSRegularExpression = try! NSRegularExpression(pattern: secretPattern)
    func bounded(_ input: [ClipboardHistoryItem], relativeTo now: Date = Date()) -> [ClipboardHistoryItem] {
        var seen = Set<String>()
        var result: [ClipboardHistoryItem] = []
        result.reserveCapacity(min(input.count, maxItems))
        for item in input where seen.insert(item.signature).inserted { result.append(item) }
        let cutoff = now.addingTimeInterval(-maxAge)
        result.removeAll { $0.isPinned == false && $0.createdAt < cutoff }
        var unpinnedBudget = max(maxItems - result.reduce(into: 0) { $0 += $1.isPinned ? 1 : 0 }, 0)
        result = result.filter { item in
            if item.isPinned { return true }
            guard unpinnedBudget > 0 else { return false }
            unpinnedBudget -= 1
            return true
        }
        var total = result.reduce(0) { $0 + $1.memoryCost }
        // Drop oldest unpinned, then oldest pinned, until under budget.
        for phase in 0..<2 where total > maxBytes {
            var index = result.count - 1
            while index >= 0, total > maxBytes {
                if phase == 1 || result[index].isPinned == false {
                    total -= result[index].memoryCost
                    result.remove(at: index)
                }
                index -= 1
            }
        }
        return result
    }
}
