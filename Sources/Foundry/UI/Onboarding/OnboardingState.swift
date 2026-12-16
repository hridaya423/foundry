import AppKit
import Foundation
import FoundryServices
import Observation

enum OnboardingStep: Int, CaseIterable {
    case welcome
    case shortcut
    case bringYourStuff
    case done
}

struct ImportSource: Identifiable, Equatable {
    enum Kind: String { case alfred, raycast }
    let kind: Kind
    var available: Int?
    var imported: Int?
    var id: Kind { kind }
    var name: String { kind == .alfred ? "Alfred" : "Raycast" }
}

enum SpotlightShortcut {
    static let symbolicHotKeyID = "64"
    static let suiteName = "com.apple.symbolichotkeys"

    static func isEnabled(symbolicHotKeys: [String: Any]?) -> Bool {
        guard let entry = symbolicHotKeys?[symbolicHotKeyID] as? [String: Any] else { return true }
        if let value = entry["value"] as? [String: Any], let keys = value["parameters"] as? [Int], keys.count == 3 {
            guard keys[1] == Int(FoundryHotkey.commandSpace.keyCode), keys[2] == Int(NSEvent.ModifierFlags.command.rawValue) else { return false }
        }
        if let enabled = entry["enabled"] as? Bool { return enabled }
        if let enabled = entry["enabled"] as? Int { return enabled != 0 }
        return true
    }

    static func isEnabledOnThisMac() -> Bool {
        let defaults = UserDefaults(suiteName: suiteName)
        return isEnabled(symbolicHotKeys: defaults?.dictionary(forKey: "AppleSymbolicHotKeys"))
    }

    static func setEnabled(_ enabled: Bool, suiteName: String = suiteName, reloadPreferences: () -> Void = reloadPreferences) -> Bool {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return false }
        var hotkeys = defaults.dictionary(forKey: "AppleSymbolicHotKeys") ?? [:]
        var entry = hotkeys[symbolicHotKeyID] as? [String: Any] ?? [:]
        entry["enabled"] = enabled
        hotkeys[symbolicHotKeyID] = entry
        defaults.set(hotkeys, forKey: "AppleSymbolicHotKeys")
        defaults.synchronize()
        reloadPreferences()
        return true
    }

    static func disableOnThisMac() -> Bool {
        setEnabled(false)
    }

    // SystemUIServer caches symbolic hotkeys through cfprefsd; restarting the
    // prefs daemon forces every client to re-read without a logout.
    static func reloadPreferences() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["cfprefsd"]
        BestEffort.attempt("reload preference cache (killall cfprefsd)") { try process.run() }
    }

    static let keyboardShortcutsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
}

@MainActor
@Observable
final class OnboardingState {
    nonisolated static let completedVersionKey = "foundry.onboarding.completedVersion"
    nonisolated static let stepKey = "foundry.onboarding.step"

    private(set) var step: OnboardingStep
    private(set) var didLaunch = false
    private(set) var openedWithoutLaunch = false
    private(set) var spotlightHoldsCommandSpace = false
    private(set) var commandSpaceHolders: [String] = []
    private(set) var commandSpaceUnreachable = false
    private(set) var importSources: [ImportSource] = []
    var startsAtLogin: Bool
    private(set) var isWaitingForSpotlight = false

    let panel: CommandPanelState
    let permissions: PermissionHealthState
    var onFinish: (() -> Void)?
    /// Fired on every step transition and finish — activation funnel telemetry.
    var onStepChanged: ((OnboardingStep) -> Void)?
    private let localState: LocalStateStore
    private let version: String
    private var spotlightPoll: Timer?
    private let detectImportSources: () -> [ImportSource]
    private let registerLoginItem: (Bool) -> Void

    init(panel: CommandPanelState, permissions: PermissionHealthState, localState: LocalStateStore = .shared,
        version: String = OnboardingState.currentVersion,
        importSources: @escaping () -> [ImportSource] = OnboardingState.detectImportSources,
        registerLoginItem: ((Bool) -> Void)? = nil) {
        self.panel = panel
        self.permissions = permissions
        self.localState = localState
        self.version = version
        self.detectImportSources = importSources
        self.startsAtLogin = panel.settings.launchAtLoginAvailable && panel.settings.launchAtLoginEnabled
        self.registerLoginItem = registerLoginItem ?? { [weak panel] in panel?.settings.setLaunchAtLogin($0) }
        self.step = localState.get(\.onboardingStep).flatMap(OnboardingStep.init(rawValue:)) ?? .welcome
        if step == .bringYourStuff || step == .done {
            self.importSources = importSources()
            if self.importSources.isEmpty { step = .done }
        }
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    static func shouldShowAutomatically(localState: LocalStateStore = .shared, configExistedAtLaunch: Bool) -> Bool {
        localState.get(\.onboardingCompletedVersion) == nil
            && (configExistedAtLaunch == false || localState.get(\.onboardingStep) != nil)
    }

    func markPresented() {
        localState.set(\.onboardingStep, step.rawValue)
    }

    var canGoBack: Bool { step != .welcome }

    private func neighbour(of step: OnboardingStep, forward: Bool) -> OnboardingStep? {
        guard var candidate = OnboardingStep(rawValue: step.rawValue + (forward ? 1 : -1)) else { return nil }
        if candidate == .bringYourStuff {
            if forward, importSources.isEmpty { importSources = detectImportSources() }
            if importSources.isEmpty { candidate = forward ? .done : .shortcut }
        }
        return candidate
    }

    func advance() {
        if step == .shortcut, needsShortcutChoice { useOptionSpace() }
        guard let next = neighbour(of: step, forward: true) else { return finish() }
        go(to: next)
    }

    func back() {
        guard let previous = neighbour(of: step, forward: false) else { return }
        go(to: previous)
    }

    func go(to next: OnboardingStep) {
        step = next
        if next == .bringYourStuff, importSources.isEmpty { importSources = detectImportSources() }
        localState.set(\.onboardingStep, next.rawValue)
        onStepChanged?(next)
    }

    func finish() {
        guard hasEnded == false else { return }
        if needsShortcutChoice { useOptionSpace() }
        if startsAtLogin != (panel.settings.launchAtLoginAvailable && panel.settings.launchAtLoginEnabled) {
            registerLoginItem(startsAtLogin)
        }
        end()
        onStepChanged?(.done)
        onFinish?()
    }

    /// Esc, Skip setup and the close button. Nothing outside Foundry changes.
    func abandon(rivals: [LauncherRival] = LauncherRival.all,
        spotlightEnabled: () -> Bool = SpotlightShortcut.isEnabledOnThisMac) {
        guard hasEnded == false else { return }
        if step != .done, !didClaimCommandSpace, panel.settings.hotkey == .commandSpace,
           commandSpaceUnreachable || spotlightEnabled() || rivals.contains(where: { $0.holdsCommandSpace() }) {
            useOptionSpace()
        }
        end()
        onFinish?()
    }

    private var hasEnded = false

    private func end() {
        hasEnded = true
        stopWaitingForSpotlight()
        panel.searchHint = nil
        localState.update { state in
            state.onboardingCompletedVersion = version
            state.onboardingStep = nil
        }
    }

    func restart() {
        hasEnded = false
        didLaunch = false
        openedWithoutLaunch = false
        startsAtLogin = panel.settings.launchAtLoginAvailable && panel.settings.launchAtLoginEnabled
        importSources = []
        takeovers = []
        didClaimCommandSpace = false
        didClaimSpotlight = false
        spotlightHoldsCommandSpace = false
        commandSpaceUnreachable = false
        commandSpaceHolders = []
        stopWaitingForSpotlight()
        go(to: .welcome)
    }

    var trialActive: Bool { !hasEnded && step == .shortcut && !didLaunch }

    func trySearch(query: String = "") {
        guard !hasEnded, step == .welcome || step == .shortcut, !panel.isPanelOpen else { return }
        if step == .welcome { advance() }
        panel.lastClosedAt = nil
        panel.resetForOpen()
        if trialActive { panel.searchHint = Self.trialHint }
        if !query.isEmpty { panel.session.query = query }
        panel.shell?.ensurePanelVisible()
    }

    static let trialHint = String(localized: "Type an app name and press Return")

    /// Fires once when the first real launch happens during the shortcut step.
    var onDidTryPanel: (() -> Void)?

    /// A result ran from the panel. Opening and closing it is not enough.
    func completeTryIt() {
        guard trialActive else { return }
        didLaunch = true
        panel.searchHint = nil
        onDidTryPanel?()
    }

    func panelClosedWithoutLaunch() {
        guard trialActive else { return }
        openedWithoutLaunch = true
    }

    /// ⌘ Space reached this window, so no global hotkey took it.
    func commandSpaceReachedWindow() {
        guard step == .shortcut, panel.settings.hotkey == .commandSpace else { return }
        commandSpaceUnreachable = true
    }

    func detectCommandSpaceHolders(rivals: [LauncherRival] = LauncherRival.all,
        spotlightEnabled: () -> Bool = SpotlightShortcut.isEnabledOnThisMac) {
        guard !changingShortcut else { return }
        commandSpaceHolders = (spotlightEnabled() ? ["Spotlight"] : []) + rivals.filter { $0.holdsCommandSpace() }.map(\.name)
    }

    var changingShortcut: Bool {
        isWaitingForSpotlight || takeovers.contains { $0.status == .working }
    }

    var shortcutUnavailable: Bool {
        panel.settings.launcherHotkeyFailed || commandSpaceUnreachable || changingShortcut
            || (panel.settings.hotkey == .commandSpace && takeovers.contains { $0.status == .failed })
    }

    var shortcutConsequences: String {
        let others = commandSpaceHolders.filter { $0 != "Spotlight" }
        var changes: [String] = []
        if commandSpaceHolders.contains("Spotlight") {
            changes.append(String(localized: "Foundry will turn off Spotlight’s ⌘ Space shortcut."))
        }
        if !others.isEmpty {
            let names = others.formatted(.list(type: .and))
            changes.append(String(localized: "Foundry will move \(names) to ⌥ Space and restart any of those apps that are running."))
        }
        return changes.joined(separator: " ")
    }

    func confirmCommandSpace() {
        let approved = commandSpaceHolders
        guard !approved.isEmpty else { return }
        claimCommandSpace(rivals: LauncherRival.all.filter { approved.contains($0.name) },
                          spotlightEnabled: { approved.contains("Spotlight") && SpotlightShortcut.isEnabledOnThisMac() })
    }

    var needsShortcutChoice: Bool {
        panel.settings.hotkey == .commandSpace && (commandSpaceUnreachable || (!didClaimCommandSpace && !commandSpaceHolders.isEmpty))
    }

    func useOptionSpace() {
        setShortcut(.optionSpace)
    }

    func setShortcut(_ shortcut: FoundryHotkey) {
        stopWaitingForSpotlight()
        if shortcut != .commandSpace { didClaimCommandSpace = false }
        panel.settings.setHotkey(shortcut)
        guard panel.settings.hotkey == shortcut else { return }
        commandSpaceHolders = []
        commandSpaceUnreachable = false
        spotlightHoldsCommandSpace = false
    }

    nonisolated static func detectImportSources() -> [ImportSource] {
        var sources: [ImportSource] = []
        let alfred = AlfredSnippetImporter(preferencesRoot: LauncherRival.alfredPreferencesRoot()).snippets().count
        if alfred > 0 { sources.append(ImportSource(kind: .alfred, available: alfred)) }
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.raycast.macos") != nil {
            sources.append(ImportSource(kind: .raycast))
        }
        return sources
    }

    func importSnippets(from kind: ImportSource.Kind, file: URL? = nil) {
        guard let index = importSources.firstIndex(where: { $0.kind == kind }) else { return }
        let incoming: [StoredSnippet]
        switch kind {
        case .alfred:
            incoming = AlfredSnippetImporter(preferencesRoot: LauncherRival.alfredPreferencesRoot()).snippets()
        case .raycast:
            guard let file, let data = try? Data(contentsOf: file),
                  let decoded = try? JSONDecoder().decode([RaycastSnippetFile].self, from: data) else { return }
            incoming = decoded.map { StoredSnippet(title: $0.name, content: $0.text, keyword: $0.keyword ?? "") }
        }
        importSources[index].imported = panel.snippets.add(incoming)
    }

    var receipt: [String] {
        var lines: [String] = []
        if shortcutUnavailable || needsShortcutChoice {
            lines.append(String(localized: "Choose a shortcut in Settings"))
        } else {
            lines.append(String(localized: "\(panel.settings.hotkey.displayName) opens Foundry"))
        }
        lines += takeovers.filter { $0.status == .done }.map { String(localized: "\($0.name) moved to ⌥ Space") }
        lines += importSources.compactMap { source in
            source.imported.flatMap { $0 > 0 ? String(localized: "\($0) snippets from \(source.name)") : nil }
        }
        return lines
    }

    private var spotlightTicks = 0

    struct Takeover: Identifiable, Equatable {
        enum Status { case working, done, failed }
        let id: String
        let name: String
        var status: Status
    }

    /// Spotlight's state lives in the flags above; this tracks the launchers
    /// moved off ⌘ Space.
    private(set) var takeovers: [Takeover] = []
    private(set) var didClaimSpotlight = false
    private(set) var didClaimCommandSpace = false

    /// Makes ⌘ Space Foundry's: turns off Spotlight's shortcut and moves any
    /// other launcher holding it to ⌥ Space.
    func claimCommandSpace(rivals: [LauncherRival] = LauncherRival.all,
        spotlightEnabled: @escaping @Sendable () -> Bool = SpotlightShortcut.isEnabledOnThisMac,
        disableSpotlight: () -> Bool = SpotlightShortcut.disableOnThisMac) {
        commandSpaceUnreachable = false
        didClaimCommandSpace = true
        if spotlightEnabled() { didClaimSpotlight = true }
        for rival in rivals where takeovers.contains(where: { $0.id == rival.id }) == false && rival.holdsCommandSpace() {
            takeovers.append(Takeover(id: rival.id, name: rival.name, status: .working))
            Task { @MainActor [weak self] in
                let released = await rival.release()
                guard let self, let index = self.takeovers.firstIndex(where: { $0.id == rival.id }) else { return }
                self.takeovers[index].status = released ? .done : .failed
                if released {
                    if self.didClaimCommandSpace { self.registerCommandSpaceIfReady() }
                    self.localState.update { state in
                        if state.releasedLaunchers.contains(rival.id) == false { state.releasedLaunchers.append(rival.id) }
                    }
                }
            }
        }
        useCommandSpace(spotlightEnabled: spotlightEnabled, disableSpotlight: disableSpotlight)
    }

    private func registerCommandSpaceIfReady() {
        guard !hasEnded, !changingShortcut, takeovers.allSatisfy({ $0.status == .done }) else { return }
        if panel.settings.hotkey == .commandSpace, panel.settings.launcherHotkeyFailed {
            // SettingsStore skips unchanged values, including a failed registration at launch.
            do {
                try panel.shell?.hotkeyChanged(.commandSpace)
            } catch {
                panel.settings.setLauncherHotkeyFailed(true)
            }
        } else {
            setShortcut(.commandSpace)
        }
    }

    func useCommandSpace(spotlightEnabled: @escaping @Sendable () -> Bool = SpotlightShortcut.isEnabledOnThisMac,
        disableSpotlight: () -> Bool = SpotlightShortcut.disableOnThisMac) {
        guard spotlightEnabled() else {
            spotlightHoldsCommandSpace = false
            registerCommandSpaceIfReady()
            return
        }
        spotlightTicks = 0
        isWaitingForSpotlight = true
        if disableSpotlight() == false {
            spotlightHoldsCommandSpace = true
        }
        spotlightPoll?.invalidate()
        spotlightPoll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.spotlightPollTick(spotlightEnabled: spotlightEnabled)
            }
        }
    }

    func spotlightPollTick(spotlightEnabled: () -> Bool) {
        guard isWaitingForSpotlight else { return }
        guard spotlightEnabled() else {
            spotlightHoldsCommandSpace = false
            stopWaitingForSpotlight()
            registerCommandSpaceIfReady()
            return
        }
        spotlightTicks += 1
        if spotlightTicks >= 10 {
            spotlightHoldsCommandSpace = true
        }
    }

    func openSpotlightShortcutSettings() {
        NSWorkspace.shared.open(SpotlightShortcut.keyboardShortcutsURL)
    }

    func stopWaitingForSpotlight() {
        spotlightPoll?.invalidate()
        spotlightPoll = nil
        isWaitingForSpotlight = false
    }
}
