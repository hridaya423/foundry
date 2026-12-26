import XCTest
import FoundryDomain
import FoundryServices
@testable import Foundry

@MainActor
final class ScriptCommandTests: XCTestCase {
    private var directory: URL!
    private var localState: LocalStateStore!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-scripts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        localState = LocalStateStore()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testCacheRefreshesAfterInPlaceEditsAndPermissionChanges() async throws {
        let path = try writeScript("demo", body: "", title: "Before")
        let store = ScriptDirectoryStore(localState: localState)
        store.directories = [directory.path]
        let provider = ScriptCommandProvider(store: store)
        XCTAssertEqual(provider.scripts().map(\.title), ["Before"])
        try "# @raycast.title After".write(toFile: path, atomically: false, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(provider.scripts().map(\.title), ["After"])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertTrue(provider.scripts().isEmpty)
    }

    func testRemovingAScriptFolderRevokesItsTrust() {
        let store = ScriptDirectoryStore(localState: LocalStateStore())
        store.directories = ["/tmp/kept", "/tmp/removed"]
        store.setTrusted(true, for: "/tmp/kept")
        store.setTrusted(true, for: "/tmp/removed")

        store.directories = ["/tmp/kept"]
        store.directories = ["/tmp/kept", "/tmp/removed"]

        XCTAssertTrue(store.isTrusted("/tmp/kept"))
        XCTAssertFalse(store.isTrusted("/tmp/removed"))
    }

    func testDirectiveParsing() throws {
        let script = try XCTUnwrap(ScriptDirectives.parse("""
        #!/bin/bash
        # @raycast.schemaVersion 1
        # @raycast.title Open Project
        # @raycast.mode fullOutput
        # @raycast.packageName Dev
        # @raycast.argument1 { "type": "text", "placeholder": "Name" }
        # @raycast.madeUp yes
        """, path: "/tmp/open.sh"))
        XCTAssertEqual(script.title, "Open Project")
        XCTAssertEqual(script.mode, .fullOutput)
        XCTAssertEqual(script.packageName, "Dev")
        XCTAssertEqual(script.arguments, [ScriptArgument(placeholder: "Name", optional: false)])
        XCTAssertEqual(script.warnings, ["Unknown directive @raycast.madeUp ignored"])
        XCTAssertNil(ScriptDirectives.parse("# @raycast.mode silent", path: "/tmp/x.sh"))
    }

    func testScanOnlyIncludesExecutableScriptsWithTitles() throws {
        try writeScript("a.sh", body: "echo hi", title: "Say Hi")
        try writeScript("b.sh", body: "echo hi", title: "Not Executable", executable: false)
        try writeScript("c.sh", body: "echo hi", title: nil)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("nested"))
        XCTAssertEqual(ScriptCommandProvider.scan(directory.path).map(\.title), ["Say Hi"])
    }

    func testProviderRequiresArgumentThenRunsWithIt() async throws {
        try writeScript("greet.sh", body: "echo \"hi $1\"", title: "Greet", extra: "# @raycast.argument1 { \"type\": \"text\", \"placeholder\": \"Name\" }")
        let store = ScriptDirectoryStore(localState: localState)
        store.directories = [directory.path]
        let provider = ScriptCommandProvider(store: store)
        let bare = await provider.results(matching: "greet")
        XCTAssertEqual(bare.first?.primaryAction.behavior as? FillQueryAction, FillQueryAction("Greet "))
        let filled = await provider.results(matching: "Greet Ada")
        XCTAssertEqual(filled.first?.primaryAction.behavior as? RunScriptAction, RunScriptAction(path: directory.appendingPathComponent("greet.sh").path, arguments: ["Ada"], mode: .compact))
        let path = directory.appendingPathComponent("greet.sh").path
        XCTAssertEqual(filled.first?.secondaryActions.first?.behavior as? RevealFileAction, RevealFileAction(path: path))
        XCTAssertEqual(filled.first?.secondaryActions.last?.behavior as? CopyToClipboardAction, CopyToClipboardAction(path))
    }

    func testMultipleRequiredArgumentsStaySeparateUntilTheScriptRuns() async throws {
        let extra = """
        # @raycast.argument1 { "type": "text", "placeholder": "Name" }
        # @raycast.argument2 { "type": "text", "placeholder": "Destination" }
        """
        try writeScript("travel.sh", body: #"echo "$# $1 | $2""#, title: "Travel", extra: extra)
        let store = ScriptDirectoryStore(localState: localState)
        store.directories = [directory.path]
        let provider = ScriptCommandProvider(store: store)
        let partial = await provider.results(matching: "Travel Ada")
        XCTAssertEqual(partial.first?.primaryAction.behavior as? FillQueryAction, FillQueryAction("Travel Ada "))
        let matches = await provider.results(matching: "Travel Ada New York")
        let action = try XCTUnwrap(matches.first?.primaryAction)
        let result = await runner(store: store).execute(CommandExecutionRequest(commandID: "travel", action: action)) { _ in }
        XCTAssertEqual(result, .success(message: "2 Ada | New York"))
    }

    func testDirectivesAcceptWindowsLineEndings() throws {
        let script = try XCTUnwrap(ScriptDirectives.parse("# @raycast.title Example\r\n# @raycast.mode silent\r\n", path: "/tmp/example"))
        XCTAssertEqual(script.title, "Example")
        XCTAssertEqual(script.mode, .silent)
    }

    func testUntrustedFolderAsksOnceAndDenialBlocksTheRun() async throws {
        let path = try writeScript("touch.sh", body: "touch \"$PWD/ran\"", title: "Touch")
        let store = ScriptDirectoryStore(localState: localState)
        var prompts = 0
        let denied = runner(store: store) { _ in prompts += 1; return false }
        let deniedOutcome = await run(denied, path: path, mode: .silent)
        XCTAssertEqual(deniedOutcome, .denied(message: "Scripts in this folder are not trusted"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path))

        let approving = runner(store: store) { _ in prompts += 1; return true }
        _ = await run(approving, path: path, mode: .silent)
        _ = await run(approving, path: path, mode: .silent)
        XCTAssertEqual(prompts, 2, "approved folders are not asked again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path))
    }

    func testCompactModeReportsLastLineAndFailuresReportStderr() async throws {
        let store = trustedStore()
        let ok = try writeScript("ok.sh", body: "echo first; echo last", title: "OK")
        let okOutcome = await run(runner(store: store), path: ok, mode: .compact)
        XCTAssertEqual(okOutcome, .success(message: "last"))
        let bad = try writeScript("bad.sh", body: "echo nope >&2; exit 3", title: "Bad")
        let badOutcome = await run(runner(store: store), path: bad, mode: .compact)
        XCTAssertEqual(badOutcome, .failure(message: "nope", retryable: true))
    }

    func testTimeoutAndOutputCap() async throws {
        let store = trustedStore()
        let slow = try writeScript("slow.sh", body: "sleep 5", title: "Slow")
        let slowOutcome = await run(runner(store: store, timeout: 1), path: slow, mode: .compact)
        XCTAssertEqual(slowOutcome, .failure(message: "slow.sh timed out after 1 s", retryable: true))

        let chatty = try writeScript("chatty.sh", body: "yes line | head -n 100000; echo END", title: "Chatty")
        let chattyOutcome = await run(runner(store: store, outputLimit: 1024), path: chatty, mode: .compact)
        XCTAssertNotEqual(chattyOutcome, .success(message: "END"), "output past the cap must be dropped")
    }

    private func trustedStore() -> ScriptDirectoryStore {
        let store = ScriptDirectoryStore(localState: localState)
        store.setTrusted(true, for: directory.path)
        return store
    }

    func testFullOutputOpensTheOutputSurface() async throws {
        let path = try writeScript("report.sh", body: "echo one; echo two", title: "Report")
        let outcome = await run(runner(store: trustedStore()), path: path, mode: .fullOutput)
        XCTAssertEqual(outcome, .open(route: .scriptOutput(title: "report.sh", text: "one\ntwo\n")))
    }

    func testProviderInvalidatesImmediatelyWhenDirectoryChanges() async throws {
        try writeScript("first.sh", body: "echo one", title: "First Command", extra: "# @raycast.packageName Tools")
        let store = ScriptDirectoryStore(localState: localState)
        store.directories = [directory.path]
        let provider = ScriptCommandProvider(store: store)

        let before = await provider.results(matching: "second")
        XCTAssertTrue(before.isEmpty)

        try writeScript("second.sh", body: "echo two", title: "Second Command", extra: "# @raycast.packageName Tools")
        let after = await provider.results(matching: "second")
        XCTAssertEqual(after.map(\.title), ["Second Command"])
    }

    private func runner(store: ScriptDirectoryStore, timeout: TimeInterval = 5, outputLimit: Int = 256 * 1024, confirm: @escaping @MainActor (String) -> Bool = { _ in true }) -> ActionRunner {
        ActionRunner.isolated(diagnostics: DiagnosticsService(), openURL: { _ in true }, scriptDirectories: store, confirmScriptDirectory: confirm, scriptTimeout: timeout, scriptOutputLimit: outputLimit)
    }

    private func run(_ runner: ActionRunner, path: String, mode: ScriptOutputMode) async -> CommandOutcome {
        await runner.execute(CommandExecutionRequest(commandID: "script", action: CommandAction(id: "script.run", title: "Run", behavior: RunScriptAction(path: path, arguments: [], mode: mode)), cancellationID: UUID())) { _ in }
    }

    @discardableResult
    private func writeScript(_ name: String, body: String, title: String?, extra: String = "", executable: Bool = true) throws -> String {
        let url = directory.appendingPathComponent(name)
        let header = title.map { "# @raycast.title \($0)\n" } ?? ""
        try "#!/bin/bash\n\(header)\(extra)\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url.path
    }
}
