import Darwin
import Foundation
import FoundryDomain
import FoundryServices

final class AppleNotesProvider: CommandProvider {
    let id = "foundry.apple-notes"

    private let runScript: @Sendable ([String]) -> ProcessResult?

    init(runScript: @escaping @Sendable ([String]) -> ProcessResult? = {
        ProcessRunner.runSynchronously(path: "/usr/bin/osascript", arguments: $0, timeout: 20, outputLimit: 4 * 1024 * 1024)
    }) {
        self.runScript = runScript
    }

    var searchPolicy: CommandProviderSearchPolicy { CommandProviderSearchPolicy(tier: .deferred) }

    func isActive(for query: String) -> Bool {
        let lowercased = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["apple notes ", "apple note ", "notes ", "note "].contains { lowercased.hasPrefix($0) }
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let search = normalizedSearch(from: request.query)
        guard search.count >= 2 else { return [] }

        let index: NotesIndex
        switch await notesCache.fetch(refresh: { self.fetchAllNotes() }) {
        case let .notes(fetched): index = fetched
        case .denied: return [deniedResult]
        case .failed: return [failedResult]
        }

        return index.search(search, limit: 8).map { note in
            CommandResult(
                id: "apple-note.\(note.id)",
                title: note.title,
                subtitle: note.preview,
                icon: CommandIcon(fallback: "AN", systemName: "note.text"),
                route: .notesSearch,
                payload: .note(id: note.id),
                primaryAction: CommandAction(
                    id: "apple-note.open.\(note.id)",
                    title: "Open in Apple Notes",
                    behavior: RunProcessAction(path: "/usr/bin/osascript", arguments: openScriptArguments(noteID: note.id))
                ),
                secondaryActions: [
                    CommandAction(id: "apple-note.copy.\(note.id)", title: "Copy Preview", behavior: CopyToClipboardAction(note.preview))
                ]
            )
        }
    }

    func defaultResults() async -> [CommandResult] {
        [
            CommandResult(
                id: "foundry.apple-notes.open",
                title: "Apple Notes",
                subtitle: "Search with: notes <text>",
                icon: CommandIcon(fallback: "AN", systemName: "note.text"),
                payload: .command,
                primaryAction: CommandAction(
                    id: "foundry.apple-notes.launch",
                    title: "Open",
                    behavior: RunProcessAction(path: "/usr/bin/open", arguments: ["-a", "Notes"])
                ),
                secondaryActions: []
            )
        ]
    }

    private func normalizedSearch(from query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()
        for prefix in ["apple notes ", "apple note ", "notes ", "note "] where lowercased.hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    struct NotesIndex: Sendable {
        struct Entry: Sendable {
            let offset: UInt32
            let length: UInt32
            let isASCII: Bool
        }

        let notes: [AppleNoteResult]
        let arena: [UInt8]
        let entries: [Entry]

        init(notes: [AppleNoteResult]) {
            self.notes = notes
            var estimatedBytes = 0
            for note in notes {
                estimatedBytes += note.title.utf8.count + note.preview.utf8.count + 1
            }
            var arena: [UInt8] = []
            arena.reserveCapacity(estimatedBytes)
            var entries: [Entry] = []
            entries.reserveCapacity(notes.count)

            for note in notes {
                let start = arena.count
                let titleASCII = Self.appendNormalizedUTF8(of: note.title, into: &arena)
                arena.append(0)
                let previewASCII = Self.appendNormalizedUTF8(of: note.preview, into: &arena)
                entries.append(Entry(
                    offset: UInt32(start),
                    length: UInt32(arena.count - start),
                    isASCII: titleASCII && previewASCII
                ))
            }
            self.arena = arena
            self.entries = entries
        }

        func search(_ query: String, limit: Int) -> [AppleNoteResult] {
            guard notes.isEmpty == false, limit > 0 else { return [] }
            var needleBytes: [UInt8] = []
            needleBytes.reserveCapacity(query.utf8.count)
            let needleASCII = Self.appendNormalizedUTF8(of: query, into: &needleBytes)
            guard needleBytes.isEmpty == false else { return [] }

            if needleBytes.contains(0) {
                let needle = query.lowercased()
                return Array(notes.lazy.filter {
                    $0.title.lowercased().contains(needle) || $0.preview.lowercased().contains(needle)
                }.prefix(limit))
            }

            var matches: [AppleNoteResult] = []
            matches.reserveCapacity(limit)
            var fallbackNeedle: String?

            arena.withUnsafeBytes { arenaBuffer in
                guard let arenaBase = arenaBuffer.baseAddress else { return }
                needleBytes.withUnsafeBytes { needleBuffer in
                    guard let needleBase = needleBuffer.baseAddress else { return }
                    let needleLength = needleBytes.count
                    for index in 0..<entries.count {
                        let entry = entries[index]
                        let entryLength = Int(entry.length)
                        guard entryLength >= needleLength else { continue }
                        let found = memmem(arenaBase.advanced(by: Int(entry.offset)), entryLength, needleBase, needleLength) != nil
                        guard found else { continue }
                        let note = notes[index]
                        if !entry.isASCII || !needleASCII {
                            let needle = fallbackNeedle ?? {
                                let lowered = query.lowercased()
                                fallbackNeedle = lowered
                                return lowered
                            }()
                            guard note.title.lowercased().contains(needle) || note.preview.lowercased().contains(needle) else { continue }
                        }
                        matches.append(note)
                        if matches.count == limit { break }
                    }
                }
            }
            return matches
        }

        private static func appendNormalizedUTF8(of string: String, into arena: inout [UInt8]) -> Bool {
            var allASCII = true
            for byte in string.utf8 where byte >= 0x80 {
                allASCII = false
                break
            }
            if allASCII {
                for byte in string.utf8 {
                    if byte >= 0x41 && byte <= 0x5A {
                        arena.append(byte &+ 0x20)
                    } else {
                        arena.append(byte)
                    }
                }
                return true
            }
            let normalized = string.lowercased().precomposedStringWithCanonicalMapping
            arena.append(contentsOf: normalized.utf8)
            return false
        }
    }

    enum Fetch: Sendable {
        case notes(NotesIndex)
        case denied
        case failed
    }

    /// Coalesces concurrent cold fetches onto one off-pool subprocess without pinning cooperative threads.
    private actor NotesCacheCoordinator {
        private var cached: (at: Date, fetch: Fetch)?
        private var inFlight: Task<Fetch, Never>?

        func fetch(refresh: @escaping @Sendable () -> Fetch) async -> Fetch {
            if let cached {
                let ttl: TimeInterval = if case .notes = cached.fetch { 60 } else { 15 }
                if Date().timeIntervalSince(cached.at) < ttl { return cached.fetch }
            }
            if let inFlight {
                return await inFlight.value
            }
            let task = Task<Fetch, Never> {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: refresh())
                    }
                }
            }
            inFlight = task
            let result = await task.value
            cached = (Date(), result)
            inFlight = nil
            return result
        }
    }

    private let notesCache = NotesCacheCoordinator()

    private func fetchAllNotes() -> Fetch {
        guard let result = runScript(listScriptArguments()) else { return .failed }
        guard result.succeeded else {
            return result.stderr.contains("-1743") || result.stderr.localizedCaseInsensitiveContains("not authori") ? .denied : .failed
        }
        let notes = BestEffort.attempt("decode notes results") {
            try JSONDecoder().decode([AppleNoteResult].self, from: Data(result.stdout.utf8))
        }
        return notes.map { .notes(NotesIndex(notes: $0)) } ?? .failed
    }

    private let deniedResult = CommandResult(
        id: "apple-note.unavailable",
        title: "Couldn’t search Apple Notes",
        subtitle: "Check Automation access in System Settings › Privacy & Security",
        icon: CommandIcon(fallback: "AN", systemName: "exclamationmark.triangle"),
        payload: .command,
        primaryAction: CommandAction(
            id: "apple-note.open-privacy",
            title: "Open Privacy Settings",
            behavior: OpenURLAction("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        ),
        secondaryActions: []
    )

    private let failedResult = CommandResult(
        id: "apple-note.failed",
        title: "Apple Notes didn’t answer",
        subtitle: "Try again in a moment",
        icon: CommandIcon(fallback: "AN", systemName: "exclamationmark.triangle"),
        payload: .command,
        primaryAction: CommandAction(
            id: "apple-note.failed.open",
            title: "Open Apple Notes",
            behavior: RunProcessAction(path: "/usr/bin/open", arguments: ["-a", "Notes"])
        ),
        secondaryActions: []
    )

    func listScriptArguments() -> [String] {
        [
            "-l", "JavaScript",
            "-e", """
            function run(argv) {
                const Notes = Application('Notes');
                const clip = (s, limit) => s.slice(0, limit).replace(/[\\uD800-\\uDBFF]$/, '');
                const strip = s => clip(String(s || ''), 600).replace(/\\s+/g, ' ').trim();
                const notes = Notes.notes;
                const ids = notes.id(), titles = notes.name(), texts = notes.plaintext();
                return JSON.stringify(ids.slice(0, 4000).map((id, i) => ({
                    id: id,
                    title: String(titles[i] || ''),
                    preview: clip(strip(texts[i]), 180),
                })));
            }
            """
        ]
    }

    func openScriptArguments(noteID: String) -> [String] {
        [
            "-l", "JavaScript",
            "-e", """
            function run(argv) {
                const target = String(argv[0] || '');
                const Notes = Application('Notes');
                let note = null;
                try {
                    const candidate = Notes.notes.byId(target);
                    if (candidate && candidate.id() === target) { note = candidate; }
                } catch (e) {}
                if (!note) { note = Notes.notes().find(n => n.id() === target); }
                if (note) { Notes.show(note); Notes.activate(); }
            }
            """,
            noteID
        ]
    }
}

struct AppleNoteResult: Decodable, Sendable {
    let id: String
    let title: String
    let preview: String
}
