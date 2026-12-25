import os
import XCTest
@testable import Foundry

final class MacUtilitiesProviderTests: XCTestCase {
    func testPortResultsRequireExplicitPortIntent() async {
        let provider = MacUtilitiesProvider()

        let bareDigits = await provider.results(matching: "2024")
        XCTAssertFalse(bareDigits.contains { $0.id.hasPrefix("mac.port.") })

        let explicit = await provider.results(matching: "port 1")
        XCTAssertTrue(explicit.contains { $0.id == "mac.port.1" })
    }

    func testQuitQueriesNameAnAppByWordPrefix() {
        XCTAssertEqual(MacUtilitiesProvider.quitRequest(in: "quit saf")?.needle, "saf")
        XCTAssertEqual(MacUtilitiesProvider.quitRequest(in: "quit")?.needle, "")
        XCTAssertEqual(MacUtilitiesProvider.quitRequest(in: "force quit chrome")?.force, true)
        XCTAssertEqual(MacUtilitiesProvider.quitRequest(in: "quit chrome")?.force, false)
        XCTAssertNil(MacUtilitiesProvider.quitRequest(in: "quite"))
        XCTAssertEqual(MacUtilitiesProvider.quitRequest(in: "kill")?.force, true)
        XCTAssertEqual(MacUtilitiesProvider.quitRequest(in: "kill saf")?.needle, "saf")

        XCTAssertTrue(MacUtilitiesProvider.appName("Google Chrome", matches: "chr"))
        XCTAssertTrue(MacUtilitiesProvider.appName("Safari", matches: ""))
        XCTAssertFalse(MacUtilitiesProvider.appName("Wallpaper", matches: "all"))
    }

    func testVolumeQueriesCarryALevel() {
        XCTAssertEqual(MacUtilitiesProvider.volumeLevel(in: "volume 50"), 50)
        XCTAssertEqual(MacUtilitiesProvider.volumeLevel(in: "set volume to 30%"), 30)
        XCTAssertEqual(MacUtilitiesProvider.volumeLevel(in: "vol 0"), 0)
        XCTAssertNil(MacUtilitiesProvider.volumeLevel(in: "volume 150"))
        XCTAssertNil(MacUtilitiesProvider.volumeLevel(in: "volume"))
        XCTAssertNil(MacUtilitiesProvider.volumeLevel(in: "50"))
    }

    func testVolumeAndAddressQueriesProduceRows() async {
        let provider = MacUtilitiesProvider()
        let volume = await provider.results(matching: "volume 40")
        XCTAssertEqual(volume.first { $0.id == "mac.volume.40" }?.title, "Set Volume to 40%")
        for query in ["my ip", "ip", "IP address", "what's my ip"] {
            XCTAssertTrue(MacUtilitiesProvider.asksForAddress(query), query)
        }
        XCTAssertFalse(MacUtilitiesProvider.asksForAddress("zip"))
    }

    func testKillPortLooksUpListenersOnly() {
        let arguments = TerminatePortAction.lookupArguments(port: 3000)
        XCTAssertTrue(arguments.contains("-sTCP:LISTEN"))
        XCTAssertTrue(arguments.contains("-iTCP:3000"))
    }

    func testKillPortNeverTargetsItsOwnProcess() {
        XCTAssertEqual(TerminatePortAction.targets(fromLookupOutput: "12\n34\n12\n\n", excluding: 34), ["12"])
    }

    func testAudioQueriesOfferEachDeviceOnlyForTheSideItHas() {
        XCTAssertEqual(MacUtilitiesProvider.audioKind(query: "input audio", hasInput: true, hasOutput: false), .input)
        XCTAssertNil(MacUtilitiesProvider.audioKind(query: "input audio", hasInput: false, hasOutput: true))
        XCTAssertEqual(MacUtilitiesProvider.audioKind(query: "audio", hasInput: true, hasOutput: true), .output)
        XCTAssertNil(MacUtilitiesProvider.audioKind(query: "audio", hasInput: true, hasOutput: false))
        XCTAssertEqual(MacUtilitiesProvider.audioKind(query: "mic", hasInput: true, hasOutput: true), .input)
    }

    func testKillRowsNameAppsWithSpacesAndSkipUnreadablePIDs() async {
        let provider = MacUtilitiesProvider(processSnapshotProvider: FixedProcesses(rows: [
            ProcessInfoRow(pid: "4242", startedAt: nil, args: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            ProcessInfoRow(pid: "not-a-pid", startedAt: nil, args: "/Applications/Google Drive.app/Contents/MacOS/Google Drive")
        ]))

        let results = await provider.results(matching: "kill google")

        XCTAssertEqual(results.filter { $0.id.hasPrefix("mac.kill.") }.map(\.title), ["Kill Google Chrome"])
    }

    func testKillFilterMatchesASCIIUnicodeMultiWordPIDAndCapsAtEight() async {
        let rows = [
            ProcessInfoRow(pid: "101", startedAt: nil, args: "/Applications/Café.app/Contents/MacOS/Café",
                executablePath: "/Applications/Café.app/Contents/MacOS/Café"),
            ProcessInfoRow(pid: "202", startedAt: nil, args: "/usr/bin/custom-arg",
                executablePath: "/Applications/SpecialHelper.app/Contents/MacOS/SpecialHelper"),
            ProcessInfoRow(pid: "303", startedAt: nil, args: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        ] + (1...20).map { index in
            ProcessInfoRow(pid: "\(1_000 + index)", startedAt: nil, args: "/usr/local/bin/worker-\(index)",
                executablePath: "/usr/local/bin/worker-\(index)")
        }
        let provider = MacUtilitiesProvider(processSnapshotProvider: FixedProcesses(rows: rows))

        let unicode = await provider.results(matching: "kill cafe")
        XCTAssertEqual(unicode.filter { $0.id.hasPrefix("mac.kill.") }.map(\.id), ["mac.kill.101"])

        let unicodeNeedle = await provider.results(matching: "kill café")
        XCTAssertEqual(unicodeNeedle.filter { $0.id.hasPrefix("mac.kill.") }.map(\.id), ["mac.kill.101"])

        let multiWord = await provider.results(matching: "kill google chrome")
        XCTAssertEqual(multiWord.filter { $0.id.hasPrefix("mac.kill.") }.map(\.id), ["mac.kill.303"])

        let byPID = await provider.results(matching: "kill 202")
        XCTAssertEqual(byPID.filter { $0.id.hasPrefix("mac.kill.") }.map(\.id), ["mac.kill.202"])

        let byExecPath = await provider.results(matching: "kill specialhelper")
        XCTAssertEqual(byExecPath.filter { $0.id.hasPrefix("mac.kill.") }.map(\.id), ["mac.kill.202"])

        let punctuationOnly = await provider.results(matching: "kill !!!")
        XCTAssertTrue(punctuationOnly.filter { $0.id.hasPrefix("mac.kill.") }.isEmpty)

        let capped = await provider.results(matching: "kill worker")
        XCTAssertEqual(capped.filter { $0.id.hasPrefix("mac.kill.") }.count, 8)
    }

    func testKillFilterHandles2000RowsAndRespectsSnapshotCachePolicy() async {
        let rows = (1...2_000).map { index in
            ProcessInfoRow(pid: "\(10_000 + index)", startedAt: nil, args: "/usr/libexec/service-\(index)",
                executablePath: "/usr/libexec/service-\(index)")
        }
        let uncachedMock = CountingProcesses(rows: rows)
        let uncachedProvider = MacUtilitiesProvider(processSnapshotProvider: uncachedMock)

        let miss = await uncachedProvider.results(matching: "kill zzznomatch")
        XCTAssertTrue(miss.filter { $0.id.hasPrefix("mac.kill.") }.isEmpty)
        let hit = await uncachedProvider.results(matching: "kill service")
        XCTAssertEqual(hit.filter { $0.id.hasPrefix("mac.kill.") }.count, 8)
        XCTAssertEqual(uncachedMock.callCount, 2)

        let cachedMock = CountingProcesses(rows: rows)
        let cachedProvider = MacUtilitiesProvider(processSnapshotProvider: cachedMock, processSnapshotTTL: 1.5)
        _ = await cachedProvider.results(matching: "kill ser")
        _ = await cachedProvider.results(matching: "kill service")
        XCTAssertEqual(cachedMock.callCount, 1)
    }

    func testKeepAwakeQuitAllAndNonMatchingQueriesWorkWithPreparedMatching() async {
        let provider = MacUtilitiesProvider(processSnapshotProvider: FixedProcesses(rows: []))

        let awake = await provider.results(matching: "coffee")
        XCTAssertTrue(awake.contains { $0.id == "mac.keepawake.toggle" })

        let quitAll = await provider.results(matching: "quit all")
        XCTAssertTrue(quitAll.contains { $0.id == "mac.quit-all" })

        let none = await provider.results(matching: "zzznomatchxyz")
        XCTAssertTrue(none.isEmpty)
    }
}

private struct FixedProcesses: ProcessSnapshotProviding {
    let rows: [ProcessInfoRow]
    func capture() -> [ProcessInfoRow] { rows }
}

private final class CountingProcesses: ProcessSnapshotProviding {
    private let rows: [ProcessInfoRow]
    private let count = OSAllocatedUnfairLock(initialState: 0)

    init(rows: [ProcessInfoRow]) {
        self.rows = rows
    }

    var callCount: Int { count.withLock { $0 } }

    func capture() -> [ProcessInfoRow] {
        count.withLock { $0 += 1 }
        return rows
    }
}
