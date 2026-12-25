import Darwin
import Foundation
import FoundryDomain
import FoundryServices
import os

final class LibraryProvider: CommandProvider {
    let id = "foundry.library"
    private let snippetsCache: StoredSnippetCache

    init(store: any SnippetStore = FileSnippetStore()) {
        snippetsCache = StoredSnippetCache(store: store)
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return [] }
        let prepared = SearchScoring.PreparedQuery(query: trimmed)

        let snippetResults = snippetsCache.current()
            .lazy
            .filter { entry in
                SearchScoring.matchPrepared(
                    query: prepared,
                    normalizedTitle: entry.title,
                    normalizedSubtitle: entry.content,
                    normalizedKeywords: entry.keywords,
                    normalizedAliases: [],
                    sensitivity: request.sensitivity
                ) != nil
            }
            .prefix(32)
            .map(\.snippet)
            .map { snippet in
                let insertAction = CommandAction(id: "snippet.insert.\(snippet.id)", title: "Insert Snippet", behavior: PasteSnippetAction(id: snippet.id))
                let copyAction = CommandAction(id: "snippet.copy.\(snippet.id)", title: "Copy Snippet", behavior: CopySnippetAction(id: snippet.id))
                let insertPrimary = request.snippetInsertAsPrimary
                return CommandResult(
                    id: "snippet.\(snippet.id)",
                    title: snippet.title,
                    subtitle: [
                        snippet.keyword.isEmpty ? nil : snippet.keyword,
                        snippet.tags.isEmpty ? nil : snippet.tags.map { "#\($0)" }.joined(separator: " "),
                        snippet.content.replacingOccurrences(of: "\n", with: " "),
                    ].compactMap { $0 }.joined(separator: " • "),
                    icon: CommandIcon(fallback: "SN", systemName: "curlybraces"),
                    searchAliases: [snippet.keyword].filter { $0.isEmpty == false },
                    searchKeywords: snippet.tags,
                    payload: .snippet(id: snippet.id),
                    primaryAction: insertPrimary ? insertAction : copyAction,
                    secondaryActions: [
                        insertPrimary ? copyAction : insertAction,
                        CommandAction(id: "snippet.edit.\(snippet.id)", title: "Edit Snippet", behavior: EditSnippetAction(id: snippet.id)),
                        CommandAction(id: "snippet.delete.\(snippet.id)", title: "Delete Snippet", behavior: DeleteSnippetAction(id: snippet.id))
                    ]
                )
            }

        return Array(snippetResults)
    }
}

private struct IndexedSnippet: Sendable {
    let snippet: StoredSnippet
    let title: String
    let content: String
    let keywords: [String]

    init(_ snippet: StoredSnippet) {
        self.snippet = snippet
        title = SearchScoring.normalize(snippet.title)
        content = SearchScoring.normalize(snippet.content)
        keywords = ([snippet.keyword] + snippet.tags).map(SearchScoring.normalize)
    }
}

private final class StoredSnippetCache: Sendable {
    private let store: any SnippetStore
    private let state = OSAllocatedUnfairLock<(signature: StoredSnippetFileSignature?, snippets: [IndexedSnippet])>(initialState: (nil, []))

    init(store: any SnippetStore) {
        self.store = store
    }

    func current() -> [IndexedSnippet] {
        let nextSignature = StoredSnippetFileSignature.forPath(store.url.path)
        return state.withLockUnchecked { state in
            if state.signature == nextSignature {
                return state.snippets
            }
            state.snippets = store.load()
                .sorted { lhs, rhs in
                    if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                    return lhs.updatedAt > rhs.updatedAt
                }
                .map(IndexedSnippet.init)
            state.signature = nextSignature
            return state.snippets
        }
    }
}

private struct StoredSnippetFileSignature: Equatable {
    let exists: Bool
    let mtimeSec: Int
    let mtimeNsec: Int
    let fileSize: Int64
    let inode: UInt64

    static func forPath(_ path: String) -> Self {
        var st = stat()
        guard stat(path, &st) == 0 else {
            return Self(exists: false, mtimeSec: 0, mtimeNsec: 0, fileSize: 0, inode: 0)
        }
        return Self(
            exists: true,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            fileSize: st.st_size,
            inode: st.st_ino
        )
    }
}
