import XCTest
import FoundryDomain
import FoundryServices
@testable import Foundry

@MainActor
final class SettingsHotkeyTests: XCTestCase {
    func testCommandRegistrationsAndRestoredSwap() throws {
        let diag = DiagnosticsService()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = ConfigService(diagnostics: diag, url: url, persistDebounce: 60, legacyDefaults: nil)
        let registry = CommandRegistry(providers: [], usageRanking: UsageRankingStore.scratch(diag), diagnostics: diag, configService: config)
        let state = CommandPanelState.isolated(
            registry: registry, actionRunner: ActionRunner.isolated(diagnostics: diag), diagnostics: diag, config: config
        )
        defer {
            config.discardPending()
            state.shutdown()
            try? FileManager.default.removeItem(at: url)
        }
        let shell = RecordingShellPort()
        state.shell = shell
        var events: [String] = []
        shell.onUnregisterCommandHotkeys = { events.append("release") }
        shell.onCommandPreferencesChanged = { events.append("commands") }
        shell.onHotkeyChanged = { key in
            XCTAssertEqual(key, .optionSpace)
            events.append("launcher")
        }
        let store = state.settings
        store.setCommandHotkey(.optionSpace, for: "test")
        XCTAssertEqual(events, ["commands"])
        events.removeAll()
        store.setCommandFavorite(true, for: "test")
        store.setCommandAliases("alias", for: "test")
        store.setCommandFallbackEligible(false, for: "test")
        XCTAssertEqual(events, [])
        events.removeAll()
        store.setUnavailableCommandHotkeys(["test"])
        store.setCommandHotkey(.optionSpace, for: "test")
        XCTAssertEqual(events, ["commands"])
        events.removeAll()
        store.setCommandEnabled(false, for: "test")
        store.setCommandEnabled(true, for: "test")
        XCTAssertEqual(events, ["commands", "commands"])

        try config.updateHotkey(.optionSpace)
        var preference = store.commandPreference(for: "test")
        let key = FoundryHotkey.commandSpace
        preference.globalHotkey = CommandHotkey(keyCode: key.keyCode, modifiers: key.modifiers, displayName: key.displayName)
        try config.updateCommandPreference(preference, for: "test")
        events.removeAll()
        state.applyRestoredConfiguration()
        XCTAssertEqual(events, ["release", "launcher", "commands"])
        XCTAssertEqual(store.commandPreference(for: "test").globalHotkey, preference.globalHotkey)
    }
}
