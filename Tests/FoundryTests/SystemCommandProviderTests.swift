import XCTest
import FoundryDomain
import FoundryServices
@testable import Foundry

final class SystemCommandProviderTests: XCTestCase {
    func testTypoInACapitalisedWordStillMatches() {
        let command = SystemCommand(id: "test", title: "Zebra Quilt", subtitle: "Stripes", aliases: [], systemIcon: "", fallback: "", actionTitle: "",
            action: LogAction(""))
        XCTAssertTrue(SearchScoring.matches(SearchScoring.PreparedQuery(query: "zebro"), searchableMask: command.searchableMask,
            normalizedTitle: command.normalizedTitle, normalizedSubtitle: command.normalizedSubtitle, normalizedAliases: [], customAliases: [],
            sensitivity: .medium))
    }

    func testHideAllFindsItsCommand() async {
        for query in ["hide all", "hide others", "hide apps", "hide windows"] {
            let titles = await SystemCommandProvider().results(matching: query).map(\.title)
            XCTAssertEqual(titles.first, "Hide All Apps", query)
        }
    }

    func testSettingsShortcutsOpenNativeSystemSettingsPanes() async throws {
        let provider = SystemCommandProvider()
        let shortcuts = [
            (query: "wifi", id: "system.settings.wifi", url: "x-apple.systempreferences:com.apple.wifi-settings.extension"),
            (query: "bluetooth", id: "system.settings.bluetooth", url: "x-apple.systempreferences:com.apple.BluetoothSettings"),
            (query: "network", id: "system.settings.network", url: "x-apple.systempreferences:com.apple.Network-Settings.extension"),
            (query: "storage", id: "system.settings.storage", url: "x-apple.systempreferences:com.apple.settings.Storage"),
            (query: "trackpad", id: "system.settings.trackpad", url: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension"),
            (query: "software update", id: "system.settings.software-update", url: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")
        ]

        for shortcut in shortcuts {
            let results = await provider.results(matching: shortcut.query)
            let result = try XCTUnwrap(results.first { $0.id == shortcut.id })
            XCTAssertEqual(result.primaryAction.behavior as? OpenURLAction, OpenURLAction(shortcut.url))
        }
    }

    func testPowerCommandsAskFirstAndEveryProcessTheyRunExists() async throws {
        let provider = SystemCommandProvider()
        for (query, id) in [("restart", "system.restart"), ("shut down", "system.shutdown"), ("log out", "system.logout"), ("lock", "system.lock-screen"), ("dns", "system.flush-dns")] {
            let results = await provider.results(matching: query)
            let result = try XCTUnwrap(results.first { $0.id == id }, id)
            if let process = result.primaryAction.behavior as? RunProcessAction {
                XCTAssertTrue(FileManager.default.isExecutableFile(atPath: process.path), "\(id) runs \(process.path)")
                XCTAssertEqual(process.confirmation != nil, ["system.restart", "system.shutdown", "system.logout"].contains(id), id)
            } else {
                XCTAssertTrue(result.primaryAction.behavior is LockScreenAction, id)
            }
        }
    }

    func testSettingsAliasesFindTheExpectedPane() async throws {
        let provider = SystemCommandProvider()

        let wifiResults = await provider.results(matching: "wireless")
        XCTAssertEqual(wifiResults.first?.id, "system.settings.wifi")

        let storageResults = await provider.results(matching: "disk space")
        XCTAssertEqual(storageResults.first?.id, "system.settings.storage")

        let bluetoothResults = await provider.results(matching: "bluetooth devices")
        XCTAssertEqual(bluetoothResults.first?.id, "system.settings.bluetooth")
    }

    func testAliasFollowedByUnrelatedTextStillFindsItsCommand() async {
        let results = await SystemCommandProvider().results(matching: "mute xyzqwk")
        XCTAssertTrue(results.contains { $0.searchAliases.contains("mute") })
    }

    func testEmptyQueryShowsNoSettingsPanes() async {
        let results = await SystemCommandProvider().results(matching: "")
        XCTAssertFalse(results.contains { CommandSettingsCatalog.isSystemSettingsPane($0.id) })
    }

    func testCommandsCatalogShowsOneSystemSettingsRow() {
        let icon = CommandIcon(fallback: "SE", systemName: nil)
        let descriptors = ["system.settings", "system.settings.wifi", "system.settings.bluetooth", "system.lock-screen"].map {
            CommandDescriptor(id: $0, sourceID: "foundry.system", title: $0, subtitle: nil, category: "System", icon: icon)
        }
        let catalog = CommandSettingsCatalog.build(descriptors: descriptors, preferences: [:], query: "")
        XCTAssertEqual(Set(catalog.rows.map(\.id)), ["system.settings", "system.lock-screen"])
    }

    func testDisablingSystemSettingsHidesEveryPane() async throws {
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-system-settings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let config = ConfigService(diagnostics: DiagnosticsService(), url: configURL)
        let registry = CommandRegistry(providers: [SystemCommandProvider()], usageRanking: UsageRankingStore.scratch(DiagnosticsService()), diagnostics: DiagnosticsService(), configService: config)
        let before = await registry.fullResults(matching: "wifi")
        XCTAssertTrue(before.contains { $0.id == "system.settings.wifi" })

        var preference = CommandPreference()
        preference.isEnabled = false
        try config.updateCommandPreference(preference, for: "system.settings")
        let after = await registry.fullResults(matching: "wifi")
        XCTAssertFalse(after.contains { CommandSettingsCatalog.isSystemSettingsPane($0.id) })
    }

    func testHiddenFilesStateParsesDefaultsOutput() {
        for output in ["1\n", "true", "YES"] {
            XCTAssertTrue(ToggleHiddenFilesAction.isShown(defaultsOutput: output), output)
        }
        for output in ["0\n", "false", "", nil] {
            XCTAssertFalse(ToggleHiddenFilesAction.isShown(defaultsOutput: output), output ?? "nil")
        }
    }

    func testCustomAliasesMergeWithoutMutatingCachedResults() async throws {
        let provider = SystemCommandProvider()
        let customRequest = CommandSearchRequest(query: "naptime", customAliases: ["system.sleep": ["naptime"]])
        let customResults = await provider.search(customRequest)
        let sleepWithCustom = try XCTUnwrap(customResults.first { $0.id == "system.sleep" })
        XCTAssertTrue(sleepWithCustom.searchAliases.contains("naptime"))

        let plainResults = await provider.results(matching: "sleep")
        let sleepPlain = try XCTUnwrap(plainResults.first { $0.id == "system.sleep" })
        XCTAssertFalse(sleepPlain.searchAliases.contains("naptime"))
    }
}
