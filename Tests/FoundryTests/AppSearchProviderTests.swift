import os
import Foundation
import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

final class AppSearchProviderTests: XCTestCase {
    func testScanKeepsAliasesAndAlternateNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try writeApp(named: "Safari Files SFR", to: root)
        try FileManager.default.moveItem(at: root.appendingPathComponent("Safari Files SFR.app"),
                                        to: root.appendingPathComponent("Browser.app"))
        let provider = AppSearchProvider(diagnostics: DiagnosticsService(), roots: [root])
        let id = "app.local.foundry.safari-files-sfr"
        for query in ["sfr fi", "browser", "local foundry", "zebra"] {
            let results = await provider.search(CommandSearchRequest(query: query, customAliases: [id: ["zebra"]]))
            XCTAssertEqual(results.map(\.id), [id], query)
            XCTAssertEqual(results.first?.searchAliases, ["zebra", "safari files sfr", "local foundry safari files sfr", "browser"])
        }
    }

    func testSearchDiscoversAppsInstalledAfterProviderInitialization() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-app-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostics = DiagnosticsService()
        let provider = AppSearchProvider(diagnostics: diagnostics, roots: [root])

        try writeApp(named: "First App", to: root)
        let firstResults = await provider.results(matching: "first app")
        XCTAssertEqual(firstResults.first?.title, "First App")

        try writeApp(named: "Second App", to: root)
        let secondResults = await provider.results(matching: "second app")
        XCTAssertEqual(secondResults.first?.title, "Second App")
    }

    func testFinderIsFoundButCoreServicesHelpersAreNot() async {
        let provider = AppSearchProvider(diagnostics: DiagnosticsService(), roots: [], extraApps: AppSearchProvider.coreServicesApps)
        let finder = await provider.results(matching: "finder")
        XCTAssertEqual(finder.first?.id, "app.com.apple.finder")
        let dock = await provider.results(matching: "dock")
        XCTAssertTrue(dock.isEmpty)
    }

    func testRunningAppsGetQuitHideAndForceQuitActions() {
        let idle = AppSearchProvider.actions(identity: "x", name: "X", path: "/Applications/X.app", bundleID: "com.x", isRunning: false).map(\.title)
        XCTAssertEqual(idle, ["Show in Finder", "Copy Path", "Copy Bundle ID"])
        let running = AppSearchProvider.actions(identity: "x", name: "X", path: "/Applications/X.app", bundleID: "com.x", isRunning: true).map(\.title)
        XCTAssertEqual(running, ["Quit", "Hide", "Force Quit", "Show in Finder", "Copy Path", "Copy Bundle ID"])
        XCTAssertTrue(ForceQuitApplicationAction(bundleID: "com.x", name: "X").style == .destructive)
    }

    func testIndexSuppliesAppsOutsideTheScannedRoots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-app-tests-\(UUID().uuidString)")
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-app-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: elsewhere) }
        try writeApp(named: "Root App", to: root)
        try writeApp(named: "Nested Elsewhere App", to: elsewhere)

        let index = FakeAppIndex(urls: [elsewhere.appendingPathComponent("Nested Elsewhere App.app")])
        let provider = AppSearchProvider(diagnostics: DiagnosticsService(), roots: [root], index: index)

        let rootResults = await provider.results(matching: "root app")
        XCTAssertEqual(rootResults.first?.title, "Root App")
        let indexedResults = await provider.results(matching: "nested elsewhere")
        XCTAssertEqual(indexedResults.first?.title, "Nested Elsewhere App")
    }

    func testIndexUpdateInvalidatesTheCacheImmediately() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-app-tests-\(UUID().uuidString)")
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-app-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: elsewhere) }
        try writeApp(named: "Late Arrival", to: elsewhere)

        let index = FakeAppIndex(urls: [])
        let provider = AppSearchProvider(diagnostics: DiagnosticsService(), roots: [root], index: index)
        let before = await provider.results(matching: "late arrival")
        XCTAssertTrue(before.isEmpty)

        index.setURLs([elsewhere.appendingPathComponent("Late Arrival.app")])
        index.fireUpdate()
        let after = await provider.results(matching: "late arrival")
        XCTAssertEqual(after.first?.title, "Late Arrival")
    }

    func testFastInfoPlistLoadingHandlesBinaryCorruptShallowAndInvalidApps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-app-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let binaryApp = root.appendingPathComponent("BinaryApp.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryApp, withIntermediateDirectories: true)
        let binaryPlist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleName": "Binary Tool", "CFBundleIdentifier": "local.foundry.binary"],
            format: .binary,
            options: 0
        )
        try binaryPlist.write(to: binaryApp.appendingPathComponent("Info.plist"))

        let corruptApp = root.appendingPathComponent("CorruptApp.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptApp, withIntermediateDirectories: true)
        try Data("not-a-valid-plist".utf8).write(to: corruptApp.appendingPathComponent("Info.plist"))

        let shallowApp = root.appendingPathComponent("ShallowApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: shallowApp, withIntermediateDirectories: true)
        let shallowPlist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleDisplayName": "Shallow Tool", "CFBundleIdentifier": "local.foundry.shallow"],
            format: .xml,
            options: 0
        )
        try shallowPlist.write(to: shallowApp.appendingPathComponent("Info.plist"))

        let notADir = root.appendingPathComponent("NotABundle.app")
        try Data("plain file".utf8).write(to: notADir)

        let missingExtra = root.appendingPathComponent("Missing.app")
        let provider = AppSearchProvider(diagnostics: DiagnosticsService(), roots: [root], extraApps: [missingExtra])

        let binaryResults = await provider.results(matching: "binary tool")
        XCTAssertEqual(binaryResults.first?.title, "Binary Tool")
        XCTAssertEqual(binaryResults.first?.id, "app.local.foundry.binary")

        let corruptResults = await provider.results(matching: "corruptapp")
        XCTAssertEqual(corruptResults.first?.title, "CorruptApp")

        let shallowResults = await provider.results(matching: "shallow tool")
        XCTAssertEqual(shallowResults.first?.title, "Shallow Tool")

        let fakeResults = await provider.results(matching: "notabundle")
        XCTAssertTrue(fakeResults.isEmpty)

        let missingResults = await provider.results(matching: "missing")
        XCTAssertTrue(missingResults.isEmpty)
    }

    private final class FakeAppIndex: AppIndexing, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: [URL]())
        var onUpdate: (@Sendable () -> Void)?

        init(urls: [URL]) { setURLs(urls) }

        func start() {}
        var urls: [URL] { state.withLock { $0 } }
        func setURLs(_ urls: [URL]) { state.withLock { $0 = urls } }
        func fireUpdate() { onUpdate?() }
    }

    private func writeApp(named name: String, to root: URL) throws {
        let app = root.appendingPathComponent("\(name).app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleDisplayName": name,
            "CFBundleIdentifier": "local.foundry.\(name.lowercased().replacingOccurrences(of: " ", with: "-"))"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Info.plist"))
    }
}
