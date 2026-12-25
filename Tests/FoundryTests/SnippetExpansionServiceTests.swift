import os
import XCTest
@testable import Foundry
import AppKit

@MainActor
final class SnippetExpansionServiceTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 100)

    private func temporaryStore() -> FileSnippetStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("expansion-snippets-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return FileSnippetStore(url: url)
    }

    private func isolatedPaste() -> DirectPasteService {
        DirectPasteService.isolated()
    }

    private func engine(_ snippets: [StoredSnippet] = [StoredSnippet(content: "Hello", keyword: "brb", updatedAt: Date(timeIntervalSince1970: 1))]) -> SnippetExpansionEngine {
        SnippetExpansionEngine(snippets: snippets, render: { RenderedSnippet(text: $0.content.uppercased(), cursorOffsetFromEnd: 0) })
    }

    func testPrefixAndModifierAreBufferedAndModifierResets() {
        var value = engine(); _ = value.receive(.character("b")); _ = value.receive(.character("r")); _ = value.receive(.modifier)
        XCTAssertEqual(value.buffer, "")
        _ = value.receive(.character("b")); _ = value.receive(.character("r")); _ = value.receive(.character("b"))
        XCTAssertEqual(value.buffer, "brb")
    }

    func testBackspaceAndExactDelimiterExpandOnceAndDeleteKeywordOnly() {
        var value = engine([StoredSnippet(id: "s1", content: "Hello", keyword: "brb", updatedAt: Date(timeIntervalSince1970: 1))])
        ["b", "r", "x"].forEach { _ = value.receive(.character($0)) }; _ = value.receive(.backspace); _ = value.receive(.character("b"))
        guard case let .expanded(expansion) = value.receive(.delimiter(" ")) else { return XCTFail("Expected expansion") }
        XCTAssertEqual(expansion, .init(snippetID: "s1", rendered: .init(text: "HELLO", cursorOffsetFromEnd: 0), delimiter: " ", deleteCount: 3))
        XCTAssertEqual(value.buffer, "")
        XCTAssertEqual(value.receive(.delimiter(" ")), .ignored)
    }

    func testRepeatedSecureInputOffBetweenKeysKeepsTheBuffer() {
        var value = engine([StoredSnippet(id: "s1", content: "Hello", keyword: "brb", updatedAt: Date(timeIntervalSince1970: 1))])
        for character in ["b", "r", "b"] {
            _ = value.receive(.secureInputChanged(false))
            _ = value.receive(.character(character))
        }
        _ = value.receive(.secureInputChanged(false))
        guard case let .expanded(expansion) = value.receive(.delimiter(" ")) else { return XCTFail("Expected expansion") }
        XCTAssertEqual(expansion.snippetID, "s1")
        XCTAssertEqual(expansion.deleteCount, 3)
    }

    func testCursorPlaceholderPlacesTheCaretBeforeTheTypedDelimiter() {
        var value = SnippetExpansionEngine(snippets: [StoredSnippet(content: "Dear {cursor}, thanks", keyword: "dear")],
            render: { SnippetRenderer.render($0.content, context: SnippetRenderContext(now: .distantPast, locale: .init(identifier: "en_US_POSIX"),
                calendar: .init(identifier: .gregorian), clipboard: "")) })
        "dear".forEach { _ = value.receive(.character(String($0))) }
        guard case let .expanded(expansion) = value.receive(.delimiter(" ")) else { return XCTFail("Expected expansion") }
        XCTAssertEqual(expansion.pasteText, "Dear , thanks ")
        XCTAssertEqual(expansion.cursorOffset, ", thanks ".count)

        var plain = engine(); "brb".forEach { _ = plain.receive(.character(String($0))) }
        guard case let .expanded(plainExpansion) = plain.receive(.delimiter("\t")) else { return XCTFail("Expected expansion") }
        XCTAssertEqual(plainExpansion.pasteText, "HELLO\t")
        XCTAssertEqual(plainExpansion.cursorOffset, 0)
    }

    func testExclusionSecureInputAndAppSwitchReset() {
        var value = SnippetExpansionEngine(snippets: [StoredSnippet(content: "x", keyword: "go")], excludedBundleIdentifiers: ["com.editor"])
        _ = value.receive(.appChanged(bundleIdentifier: "com.editor")); _ = value.receive(.character("g")); _ = value.receive(.character("o"))
        XCTAssertEqual(value.receive(.delimiter("\n")), .ignored)
        _ = value.receive(.appChanged(bundleIdentifier: "com.other")); _ = value.receive(.secureInputChanged(true)); _ = value.receive(.character("g")); _ = value.receive(.character("o"))
        XCTAssertEqual(value.receive(.delimiter(" ")), .ignored)
        _ = value.receive(.secureInputChanged(false)); _ = value.receive(.character("g")); _ = value.receive(.character("o"))
        guard case let .expanded(lateExpansion) = value.receive(.delimiter(" ")) else { return XCTFail("Expected expansion") }
        XCTAssertEqual(lateExpansion.rendered.text, "x")
        XCTAssertEqual(lateExpansion.delimiter, " ")
        XCTAssertEqual(lateExpansion.deleteCount, 2)
    }

    func testDuplicateKeywordsDisableExpansionWhilePrecedenceRemainsDeterministic() {
        let old = StoredSnippet(id: "z", content: "old", keyword: "x", updatedAt: date)
        let newer = StoredSnippet(id: "a", content: "new", keyword: "x", updatedAt: date.addingTimeInterval(1))
        var value = engine([old, newer]); _ = value.receive(.character("x"))
        XCTAssertEqual(value.receive(.delimiter("\t")), .ignored)
        var pinned = old; pinned.isPinned = true; value = engine([newer, pinned]); _ = value.receive(.character("x"))
        XCTAssertEqual(value.receive(.delimiter(" ")), .ignored)
    }

    func testSinglePassEngineInitMatchesLargeMixedUniqueAndAmbiguousSet() {
        var snippets: [StoredSnippet] = []
        snippets.reserveCapacity(1_200)
        for i in 0..<1_000 {
            snippets.append(StoredSnippet(id: "u-\(i)", content: "val-\(i)", keyword: ";k\(i)", updatedAt: date.addingTimeInterval(Double(i))))
        }
        for i in 0..<100 {
            snippets.append(StoredSnippet(id: "d1-\(i)", content: "dup1-\(i)", keyword: ";dup\(i)", updatedAt: date))
            snippets.append(StoredSnippet(id: "d2-\(i)", content: "dup2-\(i)", keyword: ";dup\(i)", updatedAt: date.addingTimeInterval(5)))
        }
        snippets.append(StoredSnippet(id: "empty-kw", content: "ignored", keyword: ""))

        var eng = SnippetExpansionEngine(snippets: snippets)
        for ch in ";k512" { _ = eng.receive(.character(String(ch))) }
        guard case let .expanded(hit) = eng.receive(.delimiter(" ")) else {
            return XCTFail("Expected unique keyword to expand")
        }
        XCTAssertEqual(hit.snippetID, "u-512")
        XCTAssertEqual(hit.rendered.text, "val-512")

        for ch in ";dup42" { _ = eng.receive(.character(String(ch))) }
        XCTAssertEqual(eng.receive(.delimiter(" ")), .ignored)
    }

    func testDeniedConfiguredServiceStartsOnceWhenAccessibilityBecomesGranted() {
        var trusted = false
        var promptCount = 0
        var startCount = 0
        var retry: (() -> Void)?
        let service = SnippetExpansionService(
            snippetStore: temporaryStore(),
            directPaste: isolatedPaste(),
            accessibilityTrusted: { trusted },
            requestAccessibilityPrompt: { promptCount += 1 },
            scheduleAccessibilityRetry: { callback in
                retry = callback
                return {}
            },
            startEventTap: {
                startCount += 1
                return true
            }
        )

        service.configure(isEnabled: true, excludedBundleIdentifiers: [])
        service.requestAccessibilityAccess()
        trusted = true
        retry?()
        retry?()

        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(startCount, 1)
        XCTAssertTrue(service.isRunning)
    }

    func testStoppingConfiguredServiceCancelsAccessibilityRetry() {
        var cancelCount = 0
        let service = SnippetExpansionService(
            snippetStore: temporaryStore(),
            directPaste: isolatedPaste(),
            accessibilityTrusted: { false },
            requestAccessibilityPrompt: {},
            scheduleAccessibilityRetry: { _ in
                return { cancelCount += 1 }
            }
        )

        service.configure(isEnabled: true, excludedBundleIdentifiers: [])
        service.requestAccessibilityAccess()
        service.stop()

        XCTAssertEqual(cancelCount, 1)
    }

    func testDisabledConfigureSkipsLoadingSnippetStore() {
        final class CountingStore: SnippetStore, Sendable {
            let url = URL(fileURLWithPath: "/tmp/counting-expansion-snippets.json")
            let loads = OSAllocatedUnfairLock(initialState: 0)
            func load() -> [StoredSnippet] {
                loads.withLock { $0 += 1 }
                return [StoredSnippet(title: "Hi", content: "Hello", keyword: "hi")]
            }
            @discardableResult func save(_ snippets: [StoredSnippet]) -> Result<Void, Error> { .success(()) }
        }

        let store = CountingStore()
        let service = SnippetExpansionService(
            snippetStore: store,
            directPaste: isolatedPaste(),
            accessibilityTrusted: { false }
        )

        service.configure(isEnabled: false, excludedBundleIdentifiers: [])
        XCTAssertEqual(store.loads.withLock { $0 }, 0)
        XCTAssertFalse(service.isRunning)

        service.configure(isEnabled: true, excludedBundleIdentifiers: [])
        XCTAssertEqual(store.loads.withLock { $0 }, 1)
    }
}
