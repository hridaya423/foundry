import XCTest
import os
import FoundryServices
@testable import Foundry

final class AppleNotesProviderTests: XCTestCase {
    func testPreviewBoundariesKeepTheListDecodable() throws {
        let script = try XCTUnwrap(AppleNotesProvider().listScriptArguments().last)
        let fixture = """
        const fixtureNotes = {
            id: () => ['1', '2', '3'], name: () => ['A', 'B', 'C'],
            plaintext: () => ['a'.repeat(179) + '😀', ' '.repeat(598) + 'b😀', 'a'.repeat(178) + '😀']
        };
        """
        let source = script.replacingOccurrences(of: "Application('Notes')", with: "({notes: fixtureNotes})")
        XCTAssertFalse(source.contains("Application("))
        let result = try XCTUnwrap(ProcessRunner.runSynchronously(path: "/usr/bin/osascript",
            arguments: ["-l", "JavaScript", "-e", fixture + "\n" + source], timeout: 20))
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(result.stdout.utf8))
        XCTAssertEqual(rows.compactMap { $0["preview"] }, [String(repeating: "a", count: 179), "b", String(repeating: "a", count: 178) + "😀"])
    }

    func testASlowNotesIsReportedAsSlowAndNotAskedAgainOnTheNextKeystroke() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let provider = AppleNotesProvider { _ in
            calls.withLock { $0 += 1 }
            return ProcessRunner.runSynchronously(path: "/bin/sleep", arguments: ["5"], timeout: 0.1)
        }

        let first = await provider.results(matching: "notes groceries")
        let second = await provider.results(matching: "notes grocerie")

        XCTAssertEqual(first.map(\.id), ["apple-note.failed"])
        XCTAssertEqual(second.map(\.id), ["apple-note.failed"])
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testRefusedAutomationPointsAtPrivacySettings() async {
        let provider = AppleNotesProvider { _ in
            ProcessRunner.runSynchronously(path: "/bin/sh", arguments: ["-c", "echo 'execution error: Not authorized to send Apple events to Notes. (-1743)' >&2; exit 1"])
        }

        let results = await provider.results(matching: "notes groceries")

        XCTAssertEqual(results.map(\.id), ["apple-note.unavailable"])
    }

    func testNotesMatchOnTitleOrPreview() async {
        let json = #"[{"id":"x-coredata://1","title":"Groceries","preview":"milk eggs"},{"id":"x-coredata://2","title":"Trip","preview":"pack milk"}]"#
        let provider = AppleNotesProvider { _ in ProcessRunner.runSynchronously(path: "/usr/bin/printf", arguments: ["%s", json]) }

        let results = await provider.results(matching: "notes milk")

        XCTAssertEqual(results.map(\.title), ["Groceries", "Trip"])
    }

    func testNotesIndexMatchesASCIIAccentedUnicodeAndEmojiWithSwiftParity() {
        let notes = [
            AppleNoteResult(id: "1", title: "Café Menu", preview: "crème brûlée"),
            AppleNoteResult(id: "2", title: "CAFE\u{0301} Notes", preview: "decomposed accent"),
            AppleNoteResult(id: "3", title: "Family 👨‍👩‍👧", preview: "summer vacation"),
            AppleNoteResult(id: "4", title: "Solo 👨", preview: "portrait"),
            AppleNoteResult(id: "5", title: "Alpha", preview: "zz\u{0301} combining"),
            AppleNoteResult(id: "6", title: "Beta", preview: "plain ascii match"),
            AppleNoteResult(id: "7", title: "Gamma", preview: "🚀 rocket launch"),
        ]
        let index = AppleNotesProvider.NotesIndex(notes: notes)
        let queries = ["café", "cafe\u{0301}", "cafe", "crème", "👨", "👨‍👩‍👧", "zz", "🚀", "plain", "ASCII"]

        for query in queries {
            let needle = query.lowercased()
            let expected = notes.filter { $0.title.lowercased().contains(needle) || $0.preview.lowercased().contains(needle) }.map(\.id)
            let actual = index.search(query, limit: 8).map(\.id)
            XCTAssertEqual(actual, expected, "Mismatch for query: \(query)")
        }
    }

    func testNotesSearchStopsAtEightMatches() async {
        let items = (0..<20).map { i in #"{"id":"n\#(i)","title":"Target Note \#(i)","preview":"body"}"# }.joined(separator: ",")
        let json = "[\(items)]"
        let provider = AppleNotesProvider { _ in ProcessRunner.runSynchronously(path: "/usr/bin/printf", arguments: ["%s", json]) }

        let results = await provider.results(matching: "notes target")

        XCTAssertEqual(results.count, 8)
        XCTAssertEqual(results.map(\.id), (0..<8).map { "apple-note.n\($0)" })
    }

    func testConcurrentColdSearchesCoalesceOntoOneScriptInvocation() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let json = #"[{"id":"x-coredata://1","title":"Quarterly Plan","preview":"roadmap"}]"#
        let provider = AppleNotesProvider { _ in
            calls.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.08)
            return ProcessRunner.runSynchronously(path: "/usr/bin/printf", arguments: ["%s", json])
        }

        let results = await withTaskGroup(of: [String].self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await provider.results(matching: "notes plan").map(\.title)
                }
            }
            var collected: [[String]] = []
            for await titles in group { collected.append(titles) }
            return collected
        }

        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(results, Array(repeating: ["Quarterly Plan"], count: 4))
    }

    func testScriptsSliceBeforeStripAndUseByIdLookup() {
        let provider = AppleNotesProvider { _ in nil }
        let listScript = provider.listScriptArguments().last ?? ""
        let openScript = provider.openScriptArguments(noteID: "x-coredata://1")[3]

        XCTAssertTrue(listScript.contains("clip(String(s || ''), 600).replace"))
        XCTAssertTrue(openScript.contains("Notes.notes.byId(target)"))
    }
}
