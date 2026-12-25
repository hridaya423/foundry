import os
import XCTest
@testable import Foundry
import FoundryServices

final class ProcessRunnerTests: XCTestCase {
    func testSynchronousRunnerDrainsBothStreams() {
        let result = ProcessRunner.runSynchronously(
            path: "/bin/sh",
            arguments: ["-c", "yes output | head -c 200000"],
            timeout: 5
        )

        XCTAssertNotNil(result)
        XCTAssertEqual(result?.exitCode, 0)
        XCTAssertEqual(result?.timedOut, false)
        XCTAssertGreaterThan(result?.stdout.count ?? 0, 100_000)
    }

    func testRunnerBoundsNewlineFreeOutputLines() {
        let limit = 1024
        let result = ProcessRunner.runSynchronously(
            path: "/bin/sh",
            arguments: ["-c", "head -c 5000000 /dev/zero | tr '\\0' x"],
            timeout: 5,
            outputLimit: limit
        )

        XCTAssertEqual(result?.exitCode, 0)
        XCTAssertLessThanOrEqual(result?.stdout.utf8.count ?? .max, limit)
    }

    func testSynchronousRunnerEscalatesTimedOutProcess() {
        let result = ProcessRunner.runSynchronously(
            path: "/bin/sh",
            arguments: ["-c", "trap '' TERM; while true; do :; done"],
            timeout: 0.1
        )

        XCTAssertNotNil(result)
        XCTAssertEqual(result?.timedOut, true)
        XCTAssertEqual(result?.cancelled, false)
    }

    func testSynchronousRunnerTerminatesDescendants() throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-descendant-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        let result = ProcessRunner.runSynchronously(
            path: "/bin/sh",
            arguments: ["-c", "trap '' TERM; sleep 30 >/dev/null 2>&1 & echo $! > '\(pidFile.path)'; wait"],
            timeout: 2
        )

        XCTAssertEqual(result?.timedOut, true)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let child = try XCTUnwrap(Int32(text))
        var alive = true
        for _ in 0..<60 where alive {
            alive = kill(child, 0) == 0
            if alive { Thread.sleep(forTimeInterval: 0.05) }
        }
        if alive { kill(child, SIGKILL) }
        XCTAssertFalse(alive, "the timed-out script's background child must not outlive it")
    }

    func testRunReturnsWhenTheChildExitsWhileItsBackgroundChildHoldsThePipe() throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-holder-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let started = Date()

        let result = ProcessRunner.runSynchronously(
            path: "/bin/sh",
            arguments: ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; echo done"],
            timeout: 20
        )

        if let text = try? String(contentsOf: pidFile, encoding: .utf8), let holder = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            kill(holder, SIGKILL)
        }
        XCTAssertEqual(result?.stdout, "done\n")
        XCTAssertEqual(result?.timedOut, false)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testAsyncRunnerTerminatesChildWhenCancelled() async {
        let task = Task {
            try await ProcessRunner.run(
                path: "/bin/sh",
                arguments: ["-c", "sleep 30"],
                timeout: 60
            )
        }

        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled process unexpectedly completed")
        } catch ProcessRunnerError.cancelled {
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
    }

    func testAsyncRunnerHandlesCancellationBeforeWorkerLaunches() async {
        let task = Task {
            try await ProcessRunner.run(
                path: "/bin/sh",
                arguments: ["-c", "sleep 1"],
                timeout: 5
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled process unexpectedly completed")
        } catch ProcessRunnerError.cancelled {
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
    }

    func testRunnerUsesEnvironmentAndCurrentDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
        let runner = SystemProcessRunner()
        let result = try await runner.run(path: "/bin/sh", arguments: ["-c", "printf '%s:%s' \"$FOUNDRY_TEST\" \"$PWD\""], environment: ["FOUNDRY_TEST": "present"], currentDirectoryURL: directory)
        XCTAssertTrue(result.stdout.hasPrefix("present:"))
        XCTAssertEqual(URL(fileURLWithPath: String(result.stdout.dropFirst("present:".count))).standardizedFileURL, directory.standardizedFileURL)
    }

    func testNonzeroExitIsDistinguishedFromLaunchFailure() async throws {
        let runner = SystemProcessRunner()
        let result = try await runner.run(path: "/bin/sh", arguments: ["-c", "exit 7"])
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.cancelled)
    }

    func testLaunchFailureIsThrown() async {
        do {
            _ = try await SystemProcessRunner().run(path: "/not/a/real/executable", arguments: [])
            XCTFail("launch should fail")
        } catch ProcessRunnerError.launchFailed {
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testStreamingOnOutputMatchesBufferedOutputAcrossStreams() async throws {
        let collected = OSAllocatedUnfairLock(initialState: [ProcessOutputLine]())
        let script = "printf 'alpha\\r\\nbeta\\n'; printf 'err-one\\nerr-two' >&2; printf 'gamma'"
        let streamed = try await ProcessRunner.run(
            path: "/bin/sh",
            arguments: ["-c", script],
            timeout: 5,
            onOutput: { line in collected.withLock { $0.append(line) } }
        )
        let buffered = try await ProcessRunner.run(
            path: "/bin/sh",
            arguments: ["-c", script],
            timeout: 5
        )

        XCTAssertEqual(streamed.exitCode, 0)
        XCTAssertEqual(streamed.stdout, buffered.stdout)
        XCTAssertEqual(streamed.stderr, buffered.stderr)
        let lines = collected.withLock { $0 }
        XCTAssertEqual(lines.filter { $0.stream == .stdout }.map(\.line), ["alpha", "beta", "gamma"])
        XCTAssertEqual(lines.filter { $0.stream == .stderr }.map(\.line), ["err-one", "err-two"])
    }

    func testStreamingAndDrainRespectOutputLimitOnHighVolumeOutput() async throws {
        let limit = 4096
        let buffered = try await ProcessRunner.run(
            path: "/bin/sh",
            arguments: ["-c", "seq 1 50000"],
            timeout: 5,
            outputLimit: limit
        )
        XCTAssertEqual(buffered.exitCode, 0)
        XCTAssertEqual(buffered.stdout.utf8.count, limit)

        let lineCount = OSAllocatedUnfairLock(initialState: 0)
        let streamed = try await ProcessRunner.run(
            path: "/bin/sh",
            arguments: ["-c", "seq 1 5000"],
            timeout: 5,
            outputLimit: limit,
            onOutput: { line in
                if line.stream == .stdout { lineCount.withLock { $0 += 1 } }
            }
        )
        XCTAssertEqual(streamed.exitCode, 0)
        XCTAssertEqual(streamed.stdout.utf8.count, limit)
        XCTAssertGreaterThan(lineCount.withLock { $0 }, 0)
    }
}
