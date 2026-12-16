import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

@MainActor
final class PanelSessionTests: XCTestCase {
    private func makeSession(providers: [CommandProvider] = []) -> PanelSession {
        let diagnostics = DiagnosticsService()
        let config = ConfigService(
            diagnostics: diagnostics,
            url: FileManager.default.temporaryDirectory.appendingPathComponent("foundry-session-\(UUID().uuidString).json"),
            legacyDefaults: nil
        )
        let registry = CommandRegistry(providers: providers, usageRanking: UsageRankingStore.scratch(diagnostics),
            diagnostics: diagnostics, configService: config)
        return PanelSession(registry: registry, searchCoordinator: CommandSearchCoordinator(registry: registry, diagnostics: diagnostics),
            configService: config, diagnostics: diagnostics)
    }

    private func result(_ id: String, payload: ResultPayload = .command) -> CommandResult {
        CommandResult(id: id, title: id, subtitle: nil, icon: CommandIcon(fallback: "T"), payload: payload,
            primaryAction: CommandAction(id: id + ".primary", title: "Open", behavior: OpenHomeAction()), secondaryActions: [])
    }

    private func searchWithDeferredMatch(onImmediate: @escaping (PanelSession) -> Void = { _ in }) async throws -> PanelSession {
        let directory = TestScratch.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileSnippetStore(url: directory.appendingPathComponent("snippets.json"))
        let query = FileSearchProvider.searchFilesCommand.title
        try store.save([
            StoredSnippet(id: "a", title: "\(query) A", content: "First"),
            StoredSnippet(id: "b", title: "\(query) B", content: "Second")
        ]).get()
        let session = makeSession(providers: [LibraryProvider(store: store), FileSearchProvider()])
        session.announce = { _ in }
        session.onSelectionDidChange = { [weak session] in
            guard let session else { return }
            session.onSelectionDidChange = nil
            XCTAssertEqual(session.results.map(\.id), ["snippet.a", "snippet.b"])
            onImmediate(session)
        }
        session.query = query
        await waitUntil { !session.isSearchLoading }
        return session
    }

    func testReturnFollowsTheNewTopResultOnFastCompletion() async throws {
        let session = try await searchWithDeferredMatch()
        XCTAssertEqual(session.results.first?.id, FileSearchProvider.commandID)
        XCTAssertEqual(session.selectedResult?.id, FileSearchProvider.commandID)
        XCTAssertEqual(session.preferredActionTitle, FileSearchProvider.searchFilesCommand.primaryAction.title)
    }

    func testMovingAwayAndBackKeepsTheImmediateOrderOnCompletion() async throws {
        let session = try await searchWithDeferredMatch {
            $0.moveSelection(offset: 1)
            XCTAssertEqual($0.selectedResultID, "snippet.b")
            $0.moveSelection(offset: -1)
        }
        XCTAssertEqual(session.results.map(\.id), ["snippet.a", "snippet.b", FileSearchProvider.commandID])
        XCTAssertEqual(session.selectedResult?.id, "snippet.a")
    }

    func testOpenActionsKeepTheirResultAndOrderOnCompletion() async throws {
        let session = try await searchWithDeferredMatch { $0.toggleActions() }
        XCTAssertEqual(session.results.map(\.id), ["snippet.a", "snippet.b", FileSearchProvider.commandID])
        XCTAssertEqual(session.selectedResult?.id, "snippet.a")
        XCTAssertEqual(session.selectedAction?.id, session.results.first?.primaryAction.id)
    }

    func testAPromotedAnswerLeavesTheListToTheOtherRows() {
        let session = makeSession()
        let calc = result("calculator.expr", payload: .calculation(expression: "6*7", value: "42"))
        session.query = "6*7"
        session.results = [calc, result("test.command")]
        session.selectedResultID = calc.id
        XCTAssertEqual(session.navigableResults.map(\.id), ["test.command"])

        session.results = [calc]
        XCTAssertEqual(session.navigableResults, [])
    }
}
