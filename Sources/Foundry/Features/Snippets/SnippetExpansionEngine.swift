import Foundation

struct SnippetExpansionEngine {
    enum Input: Equatable {
        case character(String)
        case delimiter(String)
        case backspace
        case modifier
        case navigation
        case appChanged(bundleIdentifier: String?)
        case secureInputChanged(Bool)
        case nonText
        case oversize
        case reset
    }

    struct Expansion: Equatable {
        let snippetID: String
        let rendered: RenderedSnippet
        let delimiter: String
        let deleteCount: Int

        var pasteText: String { rendered.text + delimiter }
        var cursorOffset: Int { rendered.cursorOffsetFromEnd == 0 ? 0 : rendered.cursorOffsetFromEnd + delimiter.count }
    }

    enum Output: Equatable {
        case ignored
        case expanded(Expansion)
    }

    private(set) var buffer = ""
    private(set) var isEnabled = true
    private(set) var isSecureInput = false
    private(set) var currentBundleIdentifier: String?

    private let snippets: [String: StoredSnippet]
    private let ambiguousKeywords: Set<String>
    private let excludedBundleIdentifiers: Set<String>
    private let render: (StoredSnippet) -> RenderedSnippet
    private let maxBufferLength: Int

    init(
        snippets: [StoredSnippet],
        excludedBundleIdentifiers: [String] = [],
        maxBufferLength: Int = 64,
        render: @escaping (StoredSnippet) -> RenderedSnippet = { RenderedSnippet(text: $0.content, cursorOffsetFromEnd: 0) }
    ) {
        var byKeyword: [String: StoredSnippet] = [:]
        byKeyword.reserveCapacity(snippets.count)
        var ambiguous: Set<String> = []
        for snippet in snippets where snippet.keyword.isEmpty == false {
            let keyword = snippet.keyword
            if let existing = byKeyword[keyword] {
                ambiguous.insert(keyword)
                if Self.hasHigherPriority(snippet, than: existing) {
                    byKeyword[keyword] = snippet
                }
            } else {
                byKeyword[keyword] = snippet
            }
        }
        self.snippets = byKeyword
        self.ambiguousKeywords = ambiguous
        self.excludedBundleIdentifiers = Set(excludedBundleIdentifiers)
        self.maxBufferLength = max(1, maxBufferLength)
        self.render = render
    }

    mutating func receive(_ input: Input) -> Output {
        switch input {
        case let .character(value):
            guard isEnabled, !isSecureInput, value.count == 1, value.first?.isWhitespace == false else {
                buffer = ""
                return .ignored
            }
            buffer.append(contentsOf: value)
            if buffer.count > maxBufferLength { buffer = "" }
            return .ignored
        case let .delimiter(value):
            guard isEnabled, !isSecureInput else { buffer = ""; return .ignored }
            return expand(using: value)
        case .backspace:
            guard buffer.isEmpty == false else { return .ignored }
            buffer.removeLast()
            return .ignored
        case .modifier, .navigation, .nonText, .oversize, .reset:
            buffer = ""
            return .ignored
        case let .appChanged(bundleIdentifier):
            currentBundleIdentifier = bundleIdentifier
            buffer = ""
            return .ignored
        case let .secureInputChanged(value):
            guard value != isSecureInput else { return .ignored }
            isSecureInput = value
            buffer = ""
            return .ignored
        }
    }

    mutating func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled { buffer = "" }
    }

    private mutating func expand(using delimiter: String) -> Output {
        defer { buffer = "" }
        guard !isExcluded, !ambiguousKeywords.contains(buffer), let snippet = snippets[buffer] else { return .ignored }
        return .expanded(Expansion(snippetID: snippet.id, rendered: render(snippet), delimiter: delimiter, deleteCount: buffer.count))
    }

    private var isExcluded: Bool {
        guard let currentBundleIdentifier else { return false }
        return excludedBundleIdentifiers.contains(currentBundleIdentifier)
    }

    private static func hasHigherPriority(_ lhs: StoredSnippet, than rhs: StoredSnippet) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id < rhs.id
    }
}
