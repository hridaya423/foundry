import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

@MainActor
final class CommandSearchCoordinatorTests: XCTestCase {
    func testAStaleSearchCannotPublishAfterANewerQueryStarts() async throws {
        let registry = CommandRegistry(
            providers: [QueryProvider()],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )
        let coordinator = CommandSearchCoordinator(registry: registry, diagnostics: DiagnosticsService())
        var immediateQueries: [String] = []
        var completedQueries: [String] = []

        coordinator.search(
            query: "first",
            onImmediate: { results in immediateQueries.append(contentsOf: results.map(\.title)) },
            onComplete: { results in completedQueries.append(contentsOf: results.map(\.title)) }
        )
        coordinator.search(
            query: "second",
            onImmediate: { results in immediateQueries.append(contentsOf: results.map(\.title)) },
            onComplete: { results in completedQueries.append(contentsOf: results.map(\.title)) }
        )

        await waitUntil { completedQueries.isEmpty == false }
        try await Task.sleep(for: .milliseconds(100))
        coordinator.cancel()

        XCTAssertEqual(immediateQueries, ["second"])
        XCTAssertEqual(completedQueries, ["second"])
    }

    func testProviderThatMissesTheImmediateWindowCanPublishDuringCompletion() async throws {
        let probe = SearchReleaseProbe()
        let registry = CommandRegistry(
            providers: [SlowResultProvider(probe: probe)],
            usageRanking: UsageRankingStore.scratch(DiagnosticsService()),
            diagnostics: DiagnosticsService()
        )
        let coordinator = CommandSearchCoordinator(registry: registry, diagnostics: DiagnosticsService())
        var immediateResults: [String] = []
        var completedResults: [String] = []
        let immediatePublished = expectation(description: "immediate search phase published")
        let completionPublished = expectation(description: "completion search phase published")

        coordinator.search(
            query: "slow",
            onImmediate: { results in
                immediateResults.append(contentsOf: results.map(\.title))
                immediatePublished.fulfill()
            },
            onComplete: { results in
                completedResults.append(contentsOf: results.map(\.title))
                completionPublished.fulfill()
            }
        )

        await fulfillment(of: [immediatePublished], timeout: 1)
        await probe.release()
        await fulfillment(of: [completionPublished], timeout: 1)
        coordinator.cancel()

        XCTAssertTrue(immediateResults.isEmpty)
        XCTAssertEqual(completedResults, ["Slow result"])
    }

    func testRapidBurstAgainstNonCooperativeProviderDeliversFinalQueryWithoutBusyDrop() async throws {
        let provider = NonCooperativeDelayedProvider(delay: .milliseconds(200))
        let scheduler = CommandProviderScheduler(diagnostics: DiagnosticsService())

        var previousTask: Task<([RankCandidate], [ProviderSearchTiming]), Never>?
        for index in 1...10 {
            previousTask?.cancel()
            let query = "query-\(index)"
            previousTask = Task {
                await scheduler.search(
                    query: query,
                    providers: [provider],
                    aliases: [:],
                    sensitivity: .medium,
                    timeout: .milliseconds(500)
                )
            }
            if index < 10 {
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let (candidates, timings) = await previousTask!.value
        XCTAssertEqual(timings.first?.status, .success)
        XCTAssertEqual(candidates.map(\.result.title), ["query-10"])
    }

    private struct NonCooperativeDelayedProvider: CommandProvider {
        let id = "test.non-cooperative-delayed"
        let delay: Duration

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            let milliseconds = Int(delay.components.seconds * 1_000 + delay.components.attoseconds / 1_000_000_000_000_000)
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(milliseconds)) {
                    continuation.resume()
                }
            }
            return [CommandResult(
                id: "delayed.\(request.query)",
                title: request.query,
                subtitle: nil,
                icon: CommandIcon(fallback: "D"),
                payload: .command,
                primaryAction: CommandAction(id: "delayed.\(request.query).open", title: "Open", behavior: OpenHomeAction()),
                secondaryActions: []
            )]
        }
    }

    private struct QueryProvider: CommandProvider {
        let id = "test.query-provider"

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            [CommandResult(
                id: "result.\(request.query)",
                title: request.query,
                subtitle: nil,
                icon: CommandIcon(fallback: "Q"),
                payload: .command,
                primaryAction: CommandAction(id: "open.\(request.query)", title: "Open", behavior: OpenHomeAction()),
                secondaryActions: []
            )]
        }
    }

    private struct SlowResultProvider: CommandProvider {
        let id = "test.slow-result"
        let probe: SearchReleaseProbe

        func search(_ request: CommandSearchRequest) async -> [CommandResult] {
            await probe.waitForRelease()
            return [CommandResult(
                id: "slow.result",
                title: "Slow result",
                subtitle: nil,
                icon: CommandIcon(fallback: "S"),
                payload: .command,
                primaryAction: CommandAction(id: "slow.result.open", title: "Open", behavior: OpenHomeAction()),
                secondaryActions: []
            )]
        }
    }

    private actor SearchReleaseProbe {
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func waitForRelease() async {
            if released { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }
}
