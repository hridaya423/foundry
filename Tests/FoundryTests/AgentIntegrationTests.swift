import Foundation
import os
import XCTest
@testable import Foundry

final class AgentIntegrationTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FoundryAgentIntegrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testClaudeInstallPreservesExistingHooksAndIsIdempotent() throws {
        let settingsURL = temporaryDirectory.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "permissions": ["allow": ["Bash"]],
            "hooks": [
                "PreToolUse": [
                    [
                        "matcher": "Bash",
                        "hooks": [["type": "command", "command": "/usr/local/bin/security-hook"]]
                    ]
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: existing).write(to: settingsURL)

        let executableURL = URL(fileURLWithPath: "/Applications/Foundry.app/Contents/MacOS/Foundry")
        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory, executableURL: executableURL)
        try installer.install(.claude)
        try installer.install(.claude)

        let data = try Data(contentsOf: settingsURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((root["permissions"] as? [String: Any])?["allow"] as? [String], ["Bash"])
        XCTAssertTrue(installer.status(for: .claude).installed)

        let hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        let preToolGroups = try XCTUnwrap(hooks["PreToolUse"] as? [Any])
        let managedHandlers = preToolGroups.compactMap { $0 as? [String: Any] }
            .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            .filter { $0["args"] as? [String] == ["--agent-bridge", "claude"] }
        XCTAssertEqual(managedHandlers.count, 1)
    }

    func testOpenCodeInstallRefusesToReplaceUnrelatedPlugin() throws {
        let pluginURL = temporaryDirectory.appendingPathComponent(".config/opencode/plugins/foundry-agent-bridge.js")
        try FileManager.default.createDirectory(at: pluginURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "export const ExistingPlugin = async () => ({})".write(to: pluginURL, atomically: true, encoding: .utf8)

        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory, executableURL: URL(fileURLWithPath: "/Foundry"))
        XCTAssertThrowsError(try installer.install(.opencode)) { error in
            XCTAssertEqual(error as? AgentIntegrationInstallError, .existingPlugin(pluginURL))
        }
    }

    func testOpenCodeInstallIsIdempotent() throws {
        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory, executableURL: URL(fileURLWithPath: "/Foundry"))
        try installer.install(.opencode)
        let first = try String(contentsOf: installer.openCodePluginURL, encoding: .utf8)
        try installer.install(.opencode)
        let second = try String(contentsOf: installer.openCodePluginURL, encoding: .utf8)

        XCTAssertEqual(first, second)
        XCTAssertTrue(second.contains(AgentIntegrationInstaller.managedOpenCodeMarker))
        XCTAssertTrue(second.contains(#"["--agent-bridge", "opencode"]"#))
        XCTAssertTrue(second.contains("const foundryExecutable = "))
        XCTAssertTrue(second.contains("Foundry"))
        XCTAssertFalse(second.contains("agents.sock"))
        XCTAssertTrue(installer.status(for: .opencode).installed)
    }

    func testOpenCodeInstallUpgradesLegacyManagedPlugin() throws {
        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory, executableURL: URL(fileURLWithPath: "/Foundry"))
        try FileManager.default.createDirectory(at: installer.openCodePluginURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "const foundryAgentBridgeVersion = \"foundry-agent-bridge-v1\"".write(to: installer.openCodePluginURL, atomically: true, encoding: .utf8)

        try installer.install(.opencode)

        let content = try String(contentsOf: installer.openCodePluginURL, encoding: .utf8)
        XCTAssertTrue(content.contains(AgentIntegrationInstaller.managedOpenCodeMarker))
        XCTAssertFalse(content.contains(AgentIntegrationInstaller.legacyOpenCodeMarker))
    }

    func testClaudeHookPayloadNormalizesToolInput() throws {
        let envelope = try XCTUnwrap(AgentHookBridge.normalize(
            provider: .claude,
            object: [
                "hook_event_name": "PreToolUse",
                "session_id": "session-1",
                "tool_name": "Bash",
                "tool_input": ["command": "pwd"],
                "cwd": "/tmp/foundry"
            ]
        ))

        XCTAssertEqual(envelope.provider, .claude)
        XCTAssertEqual(envelope.sessionID, "session-1")
        XCTAssertEqual(envelope.origin, .hook)
        guard case let .toolActivity(name, detail, running) = envelope.event else {
            return XCTFail("Expected a tool activity event")
        }
        XCTAssertEqual(name, "Bash")
        XCTAssertEqual(detail, #"{"command":"pwd"}"#)
        XCTAssertTrue(running)
    }

    func testOpenCodeSessionPayloadNormalizesInfoMetadata() throws {
        let envelope = try XCTUnwrap(AgentHookBridge.normalize(
            provider: .opencode,
            object: [
                "type": "session.created",
                "properties": [
                    "info": [
                        "id": "session-1",
                        "title": "Foundry work",
                        "directory": "/tmp/foundry"
                    ]
                ]
            ]
        ))

        XCTAssertEqual(envelope.provider, .opencode)
        XCTAssertEqual(envelope.sessionID, "session-1")
        guard case let .sessionStart(metadata) = envelope.event else {
            return XCTFail("Expected a session start event")
        }
        XCTAssertEqual(metadata?.title, "Foundry work")
        XCTAssertEqual(metadata?.workingDirectory, "/tmp/foundry")
        XCTAssertEqual(metadata?.project, "foundry")
    }

    func testOpenCodeIdleStatusDoesNotReportWorking() throws {
        let envelope = try XCTUnwrap(AgentHookBridge.normalize(
            provider: .opencode,
            object: [
                "type": "session.status",
                "properties": [
                    "sessionID": "session-1",
                    "status": ["type": "idle"]
                ]
            ]
        ))

        XCTAssertEqual(envelope.event, .status(.recent))
    }

    func testCodexInstallPreservesConfigurationAndIsIdempotent() throws {
        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory, executableURL: URL(fileURLWithPath: "/Applications/Foundry.app/Contents/MacOS/Foundry"))
        try FileManager.default.createDirectory(at: installer.codexHooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing: [String: Any] = ["hooks": ["Stop": [["hooks": [["type": "command", "command": "/usr/local/bin/existing"]]]]]]
        try JSONSerialization.data(withJSONObject: existing).write(to: installer.codexHooksURL)
        try "model = \"gpt-5\"\n\n[features]\nhooks = false\n".write(to: installer.codexConfigURL, atomically: true, encoding: .utf8)

        try installer.install(.codex)
        let first = try Data(contentsOf: installer.codexHooksURL)
        try installer.install(.codex)

        XCTAssertEqual(first, try Data(contentsOf: installer.codexHooksURL))
        XCTAssertTrue(installer.status(for: .codex).installed)
        let installedRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: first) as? [String: Any])
        let installedHooks = try XCTUnwrap(installedRoot["hooks"] as? [String: Any])
        let stopGroups = try XCTUnwrap(installedHooks["Stop"] as? [[String: Any]])
        XCTAssertTrue(stopGroups.contains { group in
            (group["hooks"] as? [[String: Any]])?.contains { ($0["command"] as? String) == "/usr/local/bin/existing" } == true
        })
        XCTAssertTrue(try String(contentsOf: installer.codexConfigURL, encoding: .utf8).contains("model = \"gpt-5\""))
    }

    func testCodexFeatureUpdateDoesNotRewriteOtherTables() {
        let input = "[provider]\nhooks = false\n\n[features]\nsearch = true\n"
        let updated = AgentIntegrationInstaller.upsertCodexHooksFeature(input)

        XCTAssertTrue(updated.contains("[provider]\nhooks = false"))
        XCTAssertTrue(updated.contains("[features]\nhooks = true\nsearch = true"))
    }

    func testCodexStopRemainsAvailableForAnotherTurn() throws {
        let envelope = try XCTUnwrap(AgentHookBridge.normalize(
            provider: .codex,
            object: ["hook_event_name": "Stop", "session_id": "session-1"]
        ))

        XCTAssertEqual(envelope.event, .status(.recent))
    }

    func testCursorInstallPreservesUnrelatedHooksAndRemovesLegacyInteractiveBridge() throws {
        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory, executableURL: URL(fileURLWithPath: "/Applications/Foundry.app/Contents/MacOS/Foundry"))
        try FileManager.default.createDirectory(at: installer.cursorHooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "custom": true,
            "hooks": [
                "sessionStart": [["command": "/usr/local/bin/existing"]],
                "beforeShellExecution": [["command": "'/old/Foundry' --agent-bridge cursor"]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: existing).write(to: installer.cursorHooksURL)

        try installer.install(.cursor)

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: installer.cursorHooksURL)) as? [String: Any])
        XCTAssertEqual(root["custom"] as? Bool, true)
        XCTAssertTrue(installer.status(for: .cursor).installed)
        let hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        XCTAssertEqual((hooks["sessionStart"] as? [[String: Any]])?.count, 2)
        XCTAssertNil(hooks["beforeShellExecution"])
    }

    func testCursorPayloadUsesStableParentConversationIdentity() throws {
        let envelope = try XCTUnwrap(AgentHookBridge.normalize(
            provider: .cursor,
            object: [
                "hook_event_name": "beforeSubmitPrompt",
                "parent_conversation_id": "parent-1",
                "conversation_id": "child-1",
                "prompt": "Continue",
                "cwd": "/tmp/foundry"
            ]
        ))

        XCTAssertEqual(envelope.provider, .cursor)
        XCTAssertEqual(envelope.sessionID, "parent-1")
        XCTAssertEqual(envelope.event, .userPrompt("Continue"))
    }

    func testBridgeSendsEnvelopeToSocketServer() {
        let socketDirectory = URL(fileURLWithPath: "/tmp/foundry-agent-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let socketURL = socketDirectory.appendingPathComponent("agents.sock")
        let server = AgentEventSocketServer(socketURL: socketURL)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketDirectory)
        }
        XCTAssertTrue(server.start { envelope in
            .accepted(requestID: envelope.requestID)
        })

        let envelope = AgentEventEnvelope(
            requestID: "request-1",
            provider: .claude,
            sessionID: "session-1",
            origin: .hook,
            event: .sessionStart(metadata: nil)
        )
        AgentEventSocketServer(socketURL: socketURL).stop()
        XCTAssertTrue(AgentHookBridge.send(envelope, socketURL: socketURL))
    }

    func testUninstallTakesOutOnlyFoundrysHooks() throws {
        let installer = AgentIntegrationInstaller(homeDirectory: temporaryDirectory,
            executableURL: URL(fileURLWithPath: "/Applications/Foundry.app/Contents/MacOS/Foundry"))
        let userHook: [String: Any] = ["matcher": "Bash", "hooks": [["type": "command", "command": "/usr/local/bin/security-hook"]]]
        try FileManager.default.createDirectory(at: installer.claudeSettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["model": "opus", "hooks": ["SessionStart": [userHook]]]).write(to: installer.claudeSettingsURL)

        for provider in AgentBridgeProvider.allCases {
            try installer.install(provider)
            XCTAssertTrue(installer.status(for: provider).installed, "\(provider)")
            try installer.uninstall(provider)
            XCTAssertFalse(installer.status(for: provider).installed, "\(provider)")
        }

        let claude = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: installer.claudeSettingsURL)) as? [String: Any])
        XCTAssertEqual(claude["model"] as? String, "opus")
        XCTAssertEqual(Array((claude["hooks"] as? [String: Any] ?? [:]).keys), ["SessionStart"])
        XCTAssertFalse(try String(contentsOf: installer.claudeSettingsURL, encoding: .utf8).contains("\\/"))
        for url in [installer.codexHooksURL, installer.cursorHooksURL] {
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertNil(root["hooks"], url.lastPathComponent)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.codexScriptURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.openCodePluginURL.path))
    }

    func testServerSurvivesAClientThatHangsUpBeforeTheAck() async throws {
        let socketDirectory = URL(fileURLWithPath: "/tmp/foundry-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let socketURL = socketDirectory.appendingPathComponent("agents.sock")
        let server = AgentEventSocketServer(socketURL: socketURL)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketDirectory)
        }
        let clientClosed = OSAllocatedUnfairLock(initialState: false)
        let answered = expectation(description: "first event answered")
        XCTAssertTrue(server.start { envelope in
            if envelope.requestID == "hang-up" {
                while clientClosed.withLock({ $0 }) == false { try? await Task.sleep(nanoseconds: 10_000_000) }
                answered.fulfill()
            }
            return .accepted(requestID: envelope.requestID)
        })

        let payload = try JSONEncoder().encode(AgentEventEnvelope(requestID: "hang-up", provider: .claude, sessionID: "session-1",
            origin: .hook, event: .sessionStart(metadata: nil)))
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketURL.path.utf8) + [0]) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(connected, 0)
        _ = payload.withUnsafeBytes { write(client, $0.baseAddress, payload.count) }
        shutdown(client, SHUT_WR)
        close(client)
        clientClosed.withLock { $0 = true }

        await fulfillment(of: [answered], timeout: 2)
        try await Task.sleep(nanoseconds: 300_000_000)
        let next = AgentEventEnvelope(requestID: "after", provider: .claude, sessionID: "session-2", origin: .hook,
            event: .sessionStart(metadata: nil))
        XCTAssertTrue(AgentHookBridge.send(next, socketURL: socketURL))
    }

    func testIdleClientsDoNotStarveCooperativePoolAndStopIsPrompt() async throws {
        let socketDirectory = URL(fileURLWithPath: "/tmp/foundry-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let socketURL = socketDirectory.appendingPathComponent("agents.sock")
        let server = AgentEventSocketServer(socketURL: socketURL)
        var idleClients: [Int32] = []
        defer {
            for fd in idleClients { close(fd) }
            server.stop()
            try? FileManager.default.removeItem(at: socketDirectory)
        }
        XCTAssertTrue(server.start { envelope in
            .accepted(requestID: envelope.requestID)
        })

        for _ in 0..<16 {
            let client = socket(AF_UNIX, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(client, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketURL.path.utf8) + [0]) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            XCTAssertEqual(connected, 0)
            idleClients.append(client)
        }

        // Give the accept loop a brief moment to register all 16 idle clients.
        try await Task.sleep(nanoseconds: 30_000_000)

        let poolStart = ContinuousClock.now
        let value = await Task.detached(priority: .utility) { 42 }.value
        let poolElapsed = poolStart.duration(to: .now)
        XCTAssertEqual(value, 42)
        XCTAssertLessThan(poolElapsed, .milliseconds(250))

        // A legitimate 17th client still succeeds promptly while 16 idle clients sit open.
        let envelope = AgentEventEnvelope(
            requestID: "req-17",
            provider: .claude,
            sessionID: "session-17",
            origin: .hook,
            event: .sessionStart(metadata: nil)
        )
        XCTAssertTrue(AgentHookBridge.send(envelope, socketURL: socketURL))

        // Stopping while idle clients are connected must return promptly without blocking.
        let stopStart = ContinuousClock.now
        server.stop()
        let stopElapsed = stopStart.duration(to: .now)
        XCTAssertLessThan(stopElapsed, .milliseconds(100))
    }

    func testNewlineDelimitedClientWithoutShutdownWriteReceivesImmediateAck() throws {
        let socketDirectory = URL(fileURLWithPath: "/tmp/foundry-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let socketURL = socketDirectory.appendingPathComponent("agents.sock")
        let server = AgentEventSocketServer(socketURL: socketURL)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketDirectory)
        }
        XCTAssertTrue(server.start { envelope in
            .accepted(requestID: envelope.requestID)
        })

        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(client, 0)
        defer { close(client) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketURL.path.utf8) + [0]) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(connected, 0)

        var payload = try JSONEncoder().encode(AgentEventEnvelope(
            requestID: "newline-1",
            provider: .claude,
            sessionID: "session-nl",
            origin: .hook,
            event: .sessionStart(metadata: nil)
        ))
        payload.append(0x0A)

        let start = ContinuousClock.now
        _ = payload.withUnsafeBytes { write(client, $0.baseAddress, payload.count) }
        // Intentionally do NOT call shutdown(client, SHUT_WR).
        var ackBuffer = [UInt8](repeating: 0, count: 4_096)
        let count = ackBuffer.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
        let elapsed = start.duration(to: .now)

        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThan(elapsed, .milliseconds(500))
        let ack = try JSONDecoder().decode(AgentEventAck.self, from: Data(ackBuffer.prefix(count)))
        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(ack.requestID, "newline-1")
    }
}
