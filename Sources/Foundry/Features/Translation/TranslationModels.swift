import Foundation

struct TranslationLanguage: Hashable, Sendable {
    let identifier: String
    let displayName: String
    private static let values = [
        "en": "English", "es": "Spanish", "fr": "French", "de": "German", "it": "Italian",
        "pt": "Portuguese", "ja": "Japanese", "ko": "Korean", "zh": "Chinese",
        "zh-Hans": "Chinese (Simplified)", "zh-Hant": "Chinese (Traditional)",
        "ru": "Russian", "ar": "Arabic", "hi": "Hindi",
    ]
    private static let lookup: [String: TranslationLanguage] = {
        var map: [String: TranslationLanguage] = [:]
        map.reserveCapacity(values.count * 2)
        for (key, name) in values {
            let language = TranslationLanguage(identifier: key, displayName: name)
            map[normalize(key)] = language
            map[normalize(name)] = language
        }
        return map
    }()

    static func parse(_ value: String) -> Self? {
        guard let normalized = normalizeFast(value) else { return nil }
        return lookup[normalized]
    }

    private static func normalizeFast(_ value: String) -> String? {
        var str = value
        enum FastResult {
            case ascii(String)
            case tooLong
            case nonASCII
        }
        let result: FastResult = str.withUTF8 { buf in
            var out: [UInt8] = []
            out.reserveCapacity(min(buf.count, 24))
            var pendingSpace = false
            for b in buf {
                if b >= 0x80 { return .nonASCII }
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    if out.isEmpty == false { pendingSpace = true }
                    continue
                }
                if pendingSpace {
                    if out.count >= 24 { return .tooLong }
                    out.append(0x20)
                    pendingSpace = false
                }
                if out.count >= 24 { return .tooLong }
                out.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
            }
            return .ascii(String(decoding: out, as: UTF8.self))
        }
        switch result {
        case let .ascii(normalized): return normalized.isEmpty ? nil : normalized
        case .tooLong: return nil
        case .nonASCII:
            let normalized = normalize(value)
            return normalized.isEmpty ? nil : normalized
        }
    }

    private static func normalize(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .folding(options: .caseInsensitive, locale: nil)
    }
}

struct TranslationRequest: Identifiable, Hashable, Sendable {
    let id: UUID
    let source: TranslationLanguage
    let target: TranslationLanguage
    let text: String
    init?(text: String, source: String, target: String, id: UUID = UUID()) {
        guard let source = TranslationLanguage.parse(source), let target = TranslationLanguage.parse(target) else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty == false else { return nil }
        self.id = id; self.source = source; self.target = target; self.text = text
    }
}

enum TranslationFailure: Error, Equatable, Hashable, Sendable {
    case unavailable, unsupportedPair(source: String, target: String), asset, offline, cancelled, backend(String)
    var message: String {
        switch self {
        case .unavailable: "Translation needs macOS 15 or later."
        case let .unsupportedPair(source, target): "Translation from \(source) to \(target) is not supported."
        case .asset: "Download this language in System Settings › General › Language & Region › Translation Languages."
        case .offline: "Connect to the internet to download this language pair."
        case .cancelled: "Translation was cancelled."
        case let .backend(message): "Translation failed: \(message)"
        }
    }
}
enum TranslationOutcome: Sendable { case success(String), sessionRequired, failure(TranslationFailure) }

enum TranslationAvailability: Sendable {
    case translationFramework, unavailable

    static var current: Self {
        #if canImport(Translation)
        if #available(macOS 15.0, *) { return .translationFramework }
        #endif
        return .unavailable
    }
}
