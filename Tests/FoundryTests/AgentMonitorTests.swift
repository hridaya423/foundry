import XCTest
@testable import Foundry
import FoundryServices

final class AgentMonitorTests: XCTestCase {
    func testOpenCodeCatalogDoesNotMarkEverySessionRunningFromOneProcess() {
        let unrelated = ProcessInfoRow(pid: "1", startedAt: Date(), args: "/usr/local/bin/opencode --session other-session")
        XCTAssertEqual(AgentMonitorService.openCodeCatalogStatus(sessionID: "target-session", processes: [unrelated]), .recent)
    }

    func testWorkspaceDiffIncludesStagedAndUntrackedFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(runGit(["init"], in: directory))
        try Data("staged".utf8).write(to: directory.appendingPathComponent("staged.txt"))
        XCTAssertTrue(runGit(["add", "staged.txt"], in: directory))
        try Data("untracked".utf8).write(to: directory.appendingPathComponent("untracked.txt"))

        let summary = AgentMonitorService.workspaceDiffSummary(directory: directory.path)

        XCTAssertTrue(summary?.contains("2 files") == true)
        XCTAssertTrue(summary?.contains("+1") == true)
    }

    func testWorkspaceDiffLabelsUntrackedFilesSeparatelyFromLineChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(runGit(["init"], in: directory))
        try Data("untracked\n".utf8).write(to: directory.appendingPathComponent("untracked.txt"))

        let summary = AgentMonitorService.workspaceDiffSummary(directory: directory.path)

        XCTAssertTrue(summary?.contains("1 untracked") == true)
    }

    func testWorkspaceDiffCountsFilesInsideUntrackedDirectories() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let nested = directory.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        XCTAssertTrue(runGit(["init"], in: directory))
        try Data("one\n".utf8).write(to: nested.appendingPathComponent("one.txt"))
        try Data("two\n".utf8).write(to: nested.appendingPathComponent("two.txt"))

        let summary = AgentMonitorService.workspaceDiffSummary(directory: directory.path)

        XCTAssertTrue(summary?.contains("2 files") == true)
        XCTAssertTrue(summary?.contains("2 untracked") == true)
    }

    func testNativeProcessArgumentParsingUsesArgumentCount() {
        var argumentCount: Int32 = 2
        var buffer = [UInt8]()
        withUnsafeBytes(of: &argumentCount) { buffer.append(contentsOf: $0) }
        buffer.append(contentsOf: Array("/usr/bin/claude".utf8) + [0])
        buffer.append(contentsOf: Array("claude".utf8) + [0])
        buffer.append(contentsOf: Array("--session-id".utf8) + [0])
        buffer.append(contentsOf: Array("ignored-environment-value".utf8) + [0])

        XCTAssertEqual(
            NativeProcessSnapshotProvider.parseArguments(from: buffer),
            "/usr/bin/claude claude --session-id"
        )
    }

    func testProcessInfoRowUsesFirstArgumentAsExecutableName() {
        let process = ProcessInfoRow(pid: "42", startedAt: nil, args: "/Applications/Codex.app/Contents/MacOS/Codex --resume")

        XCTAssertEqual(process.executableName, "Codex")
    }

    func testWorkspaceDiffNeverRewritesTheWatchedRepositoryIndex() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let git = { (arguments: [String]) in
            _ = ProcessRunner.runSynchronously(path: "/usr/bin/git", arguments: ["-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments, timeout: 10)
        }
        git(["init", "-q"])
        try Data("one\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        git(["add", "a.txt"])
        git(["commit", "-qm", "one"])
        try Data("one\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try Data("new\n".utf8).write(to: repo.appendingPathComponent("b.txt"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: repo.appendingPathComponent("a.txt").path)
        let index = repo.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)

        XCTAssertNotNil(AgentMonitorService.workspaceDiffSummary(directory: repo.path))

        XCTAssertEqual(try Data(contentsOf: index), before)
    }

    func testBrandProviderIconsResolveFromPackagedResources() {
        XCTAssertNotNil(AgentProviderIcon.brandResourceURL(for: .opencode))
        XCTAssertNotNil(AgentProviderIcon.brandResourceURL(for: .claude))
    }

    func testClaudeHistoryExcludesCodexBarUsageProbesAndKeepsRealSessions() {
        let now = Date()
        let timestamp = Int(now.timeIntervalSince1970 * 1_000)
        let history = [
            "{\"display\":\"/usage\",\"timestamp\":\(timestamp),\"project\":\"/Users/test/Library/Application Support/CodexBar/ClaudeProbe\",\"sessionId\":\"probe-1\"}",
            "{\"display\":\"/usage\",\"timestamp\":\(timestamp - 1_000),\"project\":\"/Users/test/Library/Application Support/CodexBar/ClaudeProbe\",\"sessionId\":\"probe-2\"}",
            "{\"display\":\"Fix the session picker\",\"timestamp\":\(timestamp - 1_000),\"project\":\"/Users/test/anvil\",\"sessionId\":\"real-1\"}",
            "{\"display\":\"Continue the session picker\",\"timestamp\":\(timestamp),\"project\":\"/Users/test/anvil\",\"sessionId\":\"real-1\"}",
            "not json"
        ].joined(separator: "\n")

        let cards = AgentMonitorService.claudeHistorySessions(from: history, now: now)

        XCTAssertEqual(cards.map(\.id), ["claude.real-1"])
        XCTAssertEqual(cards.first?.title, "Continue the session picker")
        XCTAssertEqual(cards.first?.workingDirectory, "/Users/test/anvil")
    }

    func testClaudeHistoryDoesNotOverFilterOrdinaryClaudeProbeProject() {
        let now = Date()
        let timestamp = Int(now.timeIntervalSince1970 * 1_000)
        let history = "{\"display\":\"Investigate ClaudeProbe\",\"timestamp\":\(timestamp),\"project\":\"/Users/test/projects/ClaudeProbe\",\"sessionId\":\"real-2\"}"

        let cards = AgentMonitorService.claudeHistorySessions(from: history, now: now)

        XCTAssertEqual(cards.map(\.id), ["claude.real-2"])
    }

    private func card(_ provider: AgentProviderKind, _ id: String) -> AgentSessionCard {
        AgentSessionCard(id: id, provider: provider, title: id, subtitle: "", project: "", model: "", status: .working,
            startedAt: Date(), updatedAt: Date(), openTarget: .terminal(command: "x"),
            key: AgentSessionKey(provider: provider, rawSessionID: id), origin: .catalog, capabilities: [.observe])
    }

    private struct FixedCollector: AgentMonitorCollecting {
        let cards: [AgentSessionCard]
        func collect() -> [AgentSessionCard] { cards }
    }

    @MainActor
    func testArrowsWalkActiveFirstWithinTheChosenProvider() async throws {
        var done = card(.claude, "done")
        done.status = .completed
        let agents = AgentMonitorState.isolated(collector: FixedCollector(cards: [done, card(.codex, "x"), card(.claude, "live")]))
        agents.refresh()
        for _ in 0..<50 where agents.hasLoaded == false { try await Task.sleep(for: .milliseconds(20)) }
        agents.moveSelection(offset: 1)
        XCTAssertTrue(agents.selectedSession?.status.isActive == true)
        agents.selectedProvider = .claude
        XCTAssertNil(agents.selectedSessionID)
        agents.moveSelection(offset: 1)
        agents.moveSelection(offset: 1)
        agents.moveSelection(offset: 1)
        XCTAssertEqual(agents.shelfSessions.map(\.id), ["live", "done"])
        XCTAssertEqual(agents.selectedSessionID, "done")
    }

    @MainActor
    func testReopeningThePanelKeepsTheSameCollector() async throws {
        let agents = AgentMonitorState.isolated(collector: FixedCollector(cards: [card(.claude, "live")]))
        agents.start()
        for _ in 0..<50 where agents.hasLoaded == false { try await Task.sleep(for: .milliseconds(20)) }
        agents.stopPolling()

        agents.start()
        for _ in 0..<25 where agents.sessions.map(\.id).contains("live") { try await Task.sleep(for: .milliseconds(40)) }

        XCTAssertEqual(agents.sessions.map(\.id), ["live"])
        agents.stopPolling()
    }

    func testTabsFollowPresentProviders() {
        XCTAssertEqual(AgentShelfView.tabs(for: []), [])
        XCTAssertEqual(AgentShelfView.tabs(for: [card(.codex, "a"), card(.claude, "b"), card(.codex, "c")]), [.claude, .codex])
    }

    @MainActor
    func testStatusVocabularyHasOneGreen() {
        let green = AgentSessionStatus.allCases.filter { $0.color == AgentSessionStatus.working.color }
        XCTAssertEqual(Set(green.compactMap(\.label)), ["Working"], "Running reads as Working; one green, one word")
        XCTAssertNil(AgentSessionStatus.recent.label)
    }

    func testAgentShelfProviderFilteringKeepsAllOpenCodeSessions() {
        let sessions = (0..<7).map { index in
            AgentSessionCard(
                id: "opencode.session-\(index)",
                provider: .opencode,
                title: "OpenCode Session \(index)",
                subtitle: "build",
                project: "anvil",
                model: "gpt-test",
                status: .recent,
                startedAt: Date(),
                updatedAt: Date(),
                openTarget: .terminal(command: "opencode"),
                key: AgentSessionKey(provider: .opencode, rawSessionID: "session-\(index)"),
                origin: .catalog,
                capabilities: [.observe, .jumpTerminal]
            )
        }

        let filtered = AgentShelfView.sessions(for: .opencode, in: sessions)

        XCTAssertEqual(filtered.count, 7)
        XCTAssertEqual(filtered.map(\.id), sessions.map(\.id))
    }

    func testAgentEventValidationRejectsDeadlinesOutsideTheFiveMinuteWindow() {
        let now = Date()
        let envelope = AgentEventEnvelope(
            requestID: "request-1",
            provider: .opencode,
            sessionID: "session-1",
            deadline: now.addingTimeInterval(301),
            event: .sessionStart(metadata: nil)
        )

        XCTAssertThrowsError(try envelope.validated(now: now)) { error in
            XCTAssertEqual(error as? AgentEventValidationError, .invalidDeadline)
        }
    }

    func testSessionStoreRejectsReplayAndPublishesProviderScopedSession() async {
        let store = AgentSessionStore()
        let envelope = AgentEventEnvelope(
            requestID: "request-1",
            provider: .opencode,
            sessionID: "session-1",
            origin: .plugin,
            capabilities: [.observe, .liveText, .questions],
            metadata: AgentSessionMetadata(
                title: "Foundry work",
                workingDirectory: "/tmp/foundry",
                project: "Foundry",
                model: "gpt-test"
            ),
            event: .sessionStart(metadata: nil)
        )

        let first = await store.apply(envelope)
        let replay = await store.apply(envelope)

        XCTAssertTrue(first.accepted)
        XCTAssertFalse(replay.accepted)
        XCTAssertEqual(first.cards.count, 1)
        XCTAssertEqual(first.cards.first?.origin, .plugin)
        XCTAssertTrue(first.cards.first?.capabilities.contains(.questions) == true)
        XCTAssertEqual(first.cards.first?.project, "Foundry")
    }

    func testHookSessionResumesThroughAQuotedCommandFoundryBuilds() async throws {
        let sessionID = "s'; open -a Calculator; '"
        let envelope = try XCTUnwrap(AgentHookBridge.normalize(
            provider: .claude,
            object: ["hook_event_name": "SessionStart", "session_id": sessionID, "cwd": "/tmp/foundry"]
        ))
        XCTAssertEqual(envelope.metadata?.resumeSessionID, sessionID)

        let update = await AgentSessionStore().apply(envelope)

        XCTAssertEqual(update.cards.first?.openTarget, .terminal(command: "claude --resume \(sessionID.shellQuoted)", cwd: "/tmp/foundry"))
    }

    func testLegacyTerminalCommandIsReadButNeverBecomesTheOpenTarget() async throws {
        let envelope = AgentEventEnvelope(requestID: "legacy-1", provider: .claude, sessionID: "session-1", origin: .hook,
            event: .sessionStart(metadata: nil))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any])
        object["metadata"] = ["title": "Legacy", "terminalCommand": "open -a Calculator"]
        let legacy = try JSONDecoder().decode(AgentEventEnvelope.self, from: JSONSerialization.data(withJSONObject: object))

        let update = await AgentSessionStore().apply(legacy)

        XCTAssertEqual(update.cards.first?.title, "Legacy")
        XCTAssertEqual(update.cards.first?.openTarget, .application(name: "Claude"))
    }

    func testReplayIdentifiersAreScopedToProviderAndSession() async {
        let store = AgentSessionStore()
        let first = AgentEventEnvelope(
            requestID: "shared-request",
            provider: .claude,
            sessionID: "session-1",
            eventID: "shared-event",
            event: .sessionStart(metadata: nil)
        )
        let second = AgentEventEnvelope(
            requestID: "shared-request",
            provider: .codex,
            sessionID: "session-2",
            eventID: "shared-event",
            event: .sessionStart(metadata: nil)
        )

        let firstUpdate = await store.apply(first)
        let secondUpdate = await store.apply(second)
        XCTAssertTrue(firstUpdate.accepted)
        XCTAssertTrue(secondUpdate.accepted)
    }

    func testSessionEndRemovesParentAndChildren() async {
        let store = AgentSessionStore()
        let parent = AgentEventEnvelope(
            requestID: "parent-start",
            provider: .claude,
            sessionID: "parent",
            origin: .hook,
            event: .sessionStart(metadata: nil)
        )
        let child = AgentEventEnvelope(
            requestID: "child-start",
            provider: .claude,
            sessionID: "child",
            parentSessionID: "parent",
            origin: .hook,
            event: .sessionStart(metadata: nil)
        )
        let end = AgentEventEnvelope(
            requestID: "parent-end",
            provider: .claude,
            sessionID: "parent",
            origin: .hook,
            event: .sessionEnd
        )

        _ = await store.apply(parent)
        _ = await store.apply(child)
        let update = await store.apply(end)

        XCTAssertTrue(update.accepted)
        XCTAssertTrue(update.cards.isEmpty)
    }

    func testHookSessionCannotBeDowngradedByProcessFallback() async {
        let store = AgentSessionStore()
        let fallback = AgentSessionCard(
            id: "opencode.session-1",
            provider: .opencode,
            title: "Fallback",
            subtitle: "process",
            project: nil,
            model: nil,
            status: .running,
            startedAt: Date(),
            updatedAt: Date(),
            openTarget: .application(name: "OpenCode")
        )
        _ = await store.reconcileObserved([fallback])

        let event = AgentEventEnvelope(
            requestID: "hook-start",
            provider: .opencode,
            sessionID: "session-1",
            origin: .plugin,
            event: .sessionStart(metadata: AgentSessionMetadata(
                title: "Plugin session",
                workingDirectory: nil,
                project: nil,
                model: nil
            ))
        )
        _ = await store.apply(event)
        let cards = await store.reconcileObserved([fallback])

        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.origin, .plugin)
        XCTAssertEqual(cards.first?.title, "Plugin session")
    }

    func testCatalogSessionRetainsCatalogAuthority() async {
        let store = AgentSessionStore()
        let card = AgentSessionCard(
            id: "codex.thread-1",
            provider: .codex,
            title: "Thread",
            subtitle: "Project",
            project: "Project",
            model: "gpt-test",
            status: .working,
            startedAt: Date(),
            updatedAt: Date(),
            openTarget: .deepLink(URL(string: "codex://threads/thread-1")!),
            key: AgentSessionKey(provider: .codex, rawSessionID: "thread-1"),
            origin: .catalog,
            capabilities: [.observe, .jumpTask]
        )

        let cards = await store.reconcileObserved([card])

        XCTAssertEqual(cards.first?.origin, .catalog)
        XCTAssertEqual(cards.first?.status, .working)
    }

    func testGeneratedTitleSurvivesCatalogReconciliation() async {
        let store = AgentSessionStore()
        let key = AgentSessionKey(provider: .codex, rawSessionID: "thread-2")
        let card = AgentSessionCard(
            id: "codex.thread-2",
            provider: .codex,
            title: "Original prompt",
            subtitle: "Project",
            project: "Project",
            model: "gpt-test",
            status: .recent,
            startedAt: Date(),
            updatedAt: Date(),
            openTarget: .deepLink(URL(string: "codex://threads/thread-2")!),
            key: key,
            origin: .catalog,
            capabilities: [.observe, .jumpTask],
            needsTitleGeneration: true
        )

        _ = await store.reconcileObserved([card])
        await store.updateTitle("Generated title", for: key)
        let reconciled = await store.reconcileObserved([card])

        XCTAssertEqual(reconciled.first?.title, "Generated title")
        XCTAssertEqual(reconciled.first?.needsTitleGeneration, false)
        XCTAssertEqual(reconciled.first?.isGeneratedTitle, true)
    }

    func testAgentTitleFallbackMatchesReferenceOnShortEdgeCasesAnd16KBPrompt() {
        func referenceFallbackTitle(_ prompt: String) -> String? {
            let normalized = prompt
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized.isEmpty == false else { return nil }
            let firstSentence = normalized.split(whereSeparator: { ".!?".contains($0) }).first.map(String.init) ?? normalized
            var title = firstSentence
                .replacingOccurrences(of: #"^(please|can you|could you|i want to|i need to|help me)\s+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if title.count > 52 {
                title = String(title.prefix(52)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            }
            let cleaned = title
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`")))
            return cleaned.isEmpty ? String(title.prefix(52)) : String(cleaned.prefix(64))
        }

        let longTail = String(repeating: " extra context words here", count: 700)
        let prompts = [
            "   \n\t  ",
            "please   fix the login race. And then clean up tests",
            "can you refactor the parser?\nMore details here",
            "could you optimize\n\tthe search index" + longTail,
            "i want to add dark mode",
            "i need to fix crash",
            "help me debug memory leak",
            "Please keep capital P intact",
            "...  leading ellipsis sentence. second sentence",
            "...",
            "\"quoted title\"",
            "\"\"\"",
            "please   ",
            String(repeating: "longword ", count: 2_000),
        ]

        for prompt in prompts {
            XCTAssertEqual(AgentTitleService.fallbackTitle(for: prompt), referenceFallbackTitle(prompt), "Mismatch for prompt prefix: \(prompt.prefix(40))")
        }
    }

    func testRFC3339ParserMatchesFoundationISO8601DateFormatter() {
        let formatter = ISO8601DateFormatter()
        let samples = [
            "2026-04-01T12:34:56Z",
            "2026-04-01T12:34:56z",
            "2026-04-01T12:34:56+05:30",
            "2026-04-01T12:34:56-07:00",
            "2026-04-01T12:34:56+0200",
            "2024-02-29T23:59:59Z",
            "2025-02-29T00:00:00Z",
            "1970-01-01T00:00:00Z",
            "2026-04-01T12:34:56.123Z",
            "not-a-timestamp",
            "",
        ]
        for sample in samples {
            XCTAssertEqual(AgentTimestampParser.parseISO8601(sample), formatter.date(from: sample), "Mismatch for: \(sample)")
        }
    }

    func testSessionStoreRingBufferEvictsAfterReplayLimitAndPreservesRevisionOnReject() async {
        let store = AgentSessionStore()
        let base = Date()
        let first = AgentEventEnvelope(
            requestID: "req-0",
            provider: .claude,
            sessionID: "s-ring",
            eventID: "evt-0",
            timestamp: base,
            origin: .hook,
            event: .sessionStart(metadata: nil)
        )
        let firstUpdate = await store.apply(first)
        XCTAssertTrue(firstUpdate.accepted)
        let revAfterFirst = firstUpdate.revision

        let dupUpdate = await store.apply(first)
        XCTAssertFalse(dupUpdate.accepted)
        XCTAssertEqual(dupUpdate.revision, revAfterFirst)
        XCTAssertEqual(dupUpdate.cards.count, 1)

        // Fill remaining 2,047 replay slots
        for i in 1..<2_048 {
            let env = AgentEventEnvelope(
                requestID: "req-\(i)",
                provider: .claude,
                sessionID: "s-ring",
                eventID: "evt-\(i)",
                timestamp: base.addingTimeInterval(Double(i) * 0.001),
                origin: .hook,
                event: .status(.working)
            )
            let upd = await store.apply(env)
            XCTAssertTrue(upd.accepted)
        }

        // Still in window -> rejected
        let stillDup = await store.apply(first)
        XCTAssertFalse(stillDup.accepted)

        // 2,049th unique event evicts evt-0
        let evictor = AgentEventEnvelope(
            requestID: "req-2048",
            provider: .claude,
            sessionID: "s-ring",
            eventID: "evt-2048",
            timestamp: base.addingTimeInterval(3.0),
            origin: .hook,
            event: .status(.working)
        )
        let evictUpdate = await store.apply(evictor)
        XCTAssertTrue(evictUpdate.accepted)

        // Now evt-0 with a newer timestamp is accepted again
        let replayedAfterEviction = AgentEventEnvelope(
            requestID: "req-0-again",
            provider: .claude,
            sessionID: "s-ring",
            eventID: "evt-0",
            timestamp: base.addingTimeInterval(4.0),
            origin: .hook,
            event: .status(.working)
        )
        let acceptedAgain = await store.apply(replayedAfterEviction)
        XCTAssertTrue(acceptedAgain.accepted)
    }

    func testSessionEndRemovesDeepTreeAndKeepsUnrelatedSessions() async {
        let store = AgentSessionStore()
        let now = Date()
        _ = await store.apply(AgentEventEnvelope(requestID: "r0", provider: .claude, sessionID: "root", timestamp: now, event: .sessionStart(metadata: nil)))
        _ = await store.apply(AgentEventEnvelope(requestID: "r1", provider: .claude, sessionID: "c1", parentSessionID: "root", timestamp: now, event: .sessionStart(metadata: nil)))
        _ = await store.apply(AgentEventEnvelope(requestID: "r2", provider: .claude, sessionID: "gc1", parentSessionID: "c1", timestamp: now, event: .sessionStart(metadata: nil)))
        _ = await store.apply(AgentEventEnvelope(requestID: "r3", provider: .claude, sessionID: "other", timestamp: now, event: .sessionStart(metadata: nil)))
        _ = await store.apply(AgentEventEnvelope(requestID: "r4", provider: .codex, sessionID: "c1", parentSessionID: "root", timestamp: now, event: .sessionStart(metadata: nil)))

        let end = await store.apply(AgentEventEnvelope(requestID: "r5", provider: .claude, sessionID: "root", timestamp: now.addingTimeInterval(1), event: .sessionEnd))
        XCTAssertTrue(end.accepted)
        XCTAssertEqual(Set(end.cards.map(\.id)), ["claude.other", "codex.c1"])
    }

    private func runGit(_ arguments: [String], in directory: URL) -> Bool {
        ProcessRunner.runSynchronously(path: "/usr/bin/git", arguments: ["-C", directory.path] + arguments, timeout: 10)?.succeeded == true
    }
}
