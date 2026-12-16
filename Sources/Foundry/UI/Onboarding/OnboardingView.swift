import AppKit
import FoundryDomain
import SwiftUI

private typealias Brand = FoundryTheme.Brand

struct OnboardingView: View {
    var state: OnboardingState
    var keyboard: KeyboardMirror

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var windowState
    /// The opening plays when the user can first see it: macOS may open the
    /// window behind the frontmost app and bring it forward later.
    @State private var windowSeen = false
    /// Offscreen renders never become key.
    var opensImmediately = false
    @State private var demoKeys: Set<String> = []
    @State private var confirmingShortcut = false

    static let size = CGSize(width: 880, height: 580)
    private static let margin: CGFloat = 64
    /// Level with the lists on the other steps.
    private static let keyboardTop: CGFloat = 177
    private static let controlsTop: CGFloat = 406
    /// Every list starts the same distance under its headline.
    private static let listGap: CGFloat = 36
    private static let welcomeMarkHeight: CGFloat = 350
    private var panel: CommandPanelState { state.panel }
    private var hotkey: FoundryHotkey { panel.settings.hotkey }
    private var shownShortcut: FoundryHotkey { state.needsShortcutChoice ? .optionSpace : hotkey }
    private var chordReady: Bool { !state.needsShortcutChoice && !state.shortcutUnavailable }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RadialGradient(colors: [Brand.inkGlow, Brand.ink], center: UnitPoint(x: 0.65, y: 0.45), startRadius: 0, endRadius: 640)

            if state.step == .shortcut {
                EllipticalGradient(colors: [Brand.accentGlow, .clear])
                    .frame(width: 680, height: 260)
                    .offset(x: 80, y: 230)
                    .opacity(state.didLaunch && chordReady ? 1 : 0)
                    .animation(Brand.Motion.enter, value: state.didLaunch && chordReady)
                    .allowsHitTesting(false)
                ChalkKeyboard(modifiers: chord.modifiers, keyCode: chord.keyCode, hot: state.didLaunch && chordReady) { key, lit in
                    keyboard.isPressed(key) || demoKeys.contains(key.id) || (lit && keyboard.flashing)
                }
                    .padding(.top, Self.keyboardTop)
                    .padding(.horizontal, Self.margin)
                    .transition(.opacity)
            }

            if windowSeen || opensImmediately {
                stepContent
                    .id(state.step)
                    .transition(stepTransition)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                footer
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // The titlebar is transparent; the brand ground runs under it.
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .animation(Brand.Motion.step, value: state.step)
        .onChange(of: windowState, initial: true) { _, state in
            if state == .key { windowSeen = true }
        }
        .onAppear {
            let dialog = $confirmingShortcut
            keyboard.onType = { [state] text in
                guard state.step == .welcome, !state.panel.isPanelOpen else { return false }
                state.trySearch(query: text)
                return true
            }
            keyboard.onRecord = { [state] recorded in
                if recorded == .commandSpace {
                    state.detectCommandSpaceHolders()
                    if !state.commandSpaceHolders.isEmpty {
                        dialog.wrappedValue = true
                        return
                    }
                }
                state.setShortcut(recorded)
            }
            keyboard.onCommandSpace = { [state] in state.commandSpaceReachedWindow() }
        }
        .onChange(of: panel.presentationToken) { _, _ in
            if state.trialActive {
                panel.searchHint = OnboardingState.trialHint
                if chordReady { keyboard.flash() }
            }
        }
        .onChange(of: panel.isPanelOpen) { _, isOpen in
            guard !isOpen, state.trialActive else { return }
            panel.searchHint = nil
            state.panelClosedWithoutLaunch()
        }
        .onChange(of: state.step) { _, step in
            keyboard.isRecording = false
            if panel.isPanelOpen == false { announce(Self.spokenTitle(for: step, receipt: state.receipt)) }
        }
        .onChange(of: state.didLaunch) { _, launched in
            if launched { announce(String(localized: "Result selected. Return to the guide to set your shortcut.")) }
        }
        .onExitCommand { state.abandon() }
        .confirmationDialog("Change other shortcuts?", isPresented: $confirmingShortcut, titleVisibility: .visible) {
            Button("Use ⌘ Space for Foundry", role: .destructive) { state.confirmCommandSpace() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(state.shortcutConsequences)
        }
    }

    static func spokenTitle(for step: OnboardingStep, receipt: [String]) -> String {
        switch step {
        case .welcome: String(localized: "Welcome to Foundry")
        case .shortcut: String(localized: "Your search shortcut")
        case .bringYourStuff: String(localized: "Bring your snippets")
        case .done: receipt.joined(separator: ". ")
        }
    }

    private func announce(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// A crossfade; the slight blur makes the two steps read as one change.
    private var stepTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .modifier(active: StepBlur(radius: 4), identity: StepBlur(radius: 0)))
    }

    private var chord: (modifiers: UInt32, keyCode: UInt32?) {
        keyboard.isRecording ? (keyboard.heldModifiers, nil) : (shownShortcut.modifiers, shownShortcut.keyCode)
    }

    @ViewBuilder
    private var stepContent: some View {
        switch state.step {
        case .welcome: welcomeStep
        case .shortcut: shortcutStep
        case .bringYourStuff: bringYourStuffStep
        case .done: doneStep
        }
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.horizontal, Self.margin)
            .padding(.top, Self.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Welcome

    private var welcomeStep: some View {
        ZStack(alignment: .bottomLeading) {
            CastMark()
                .frame(height: Self.welcomeMarkHeight)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            VStack(alignment: .leading, spacing: 18) {
                BrandHeadline(lines: ["Welcome", "to Foundry"], large: true)
                HStack(spacing: 10) {
                    Text("Type an app name or try")
                        .font(Brand.lead)
                        .foregroundStyle(Brand.muted)
                    Button { state.trySearch(query: "maps") } label: {
                        HStack(spacing: 4) {
                            ForEach(["M", "A", "P", "S"], id: \.self) { BrandKbd(key: $0) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Search for Maps")
                    .help("Search for Maps")
                }
            }
            .frame(maxWidth: 390, alignment: .leading)
        }
        .padding(.horizontal, Self.margin)
        .padding(.top, 72)
        .padding(.bottom, Self.size.height - 72 - Self.welcomeMarkHeight)
    }

    // MARK: Shortcut

    private var shortcutStep: some View {
        page {
            shortcutHeadline
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 20) {
                ShortcutField(recording: keyboard.isRecording, suggested: state.needsShortcutChoice,
                              keys: keyboard.isRecording ? heldKeys : hotkeyKeys) { keyboard.isRecording.toggle() }
                Spacer(minLength: 0)
                if !keyboard.isRecording { shortcutStatus }
            }
            .frame(height: Self.size.height - Self.controlsTop, alignment: .top)
        }
        .onAppear {
            if !opensImmediately { state.detectCommandSpaceHolders() }
        }
        .task(id: chordReady && !keyboard.isRecording && windowState == .key && !reduceMotion && !panel.isPanelOpen) {
            guard chordReady, !keyboard.isRecording, windowState == .key, !reduceMotion, !panel.isPanelOpen else { return }
            await demonstratePress()
        }
    }

    @ViewBuilder
    private var shortcutHeadline: some View {
        if keyboard.isRecording {
            BrandHeadline(lines: ["Record a shortcut"], lead: "Hold Command, Option or Control and press a key. Press Escape to cancel.")
        } else if state.needsShortcutChoice {
            let holders = state.commandSpaceHolders.formatted(.list(type: .and))
            BrandHeadline(lines: ["Choose your shortcut"],
                          lead: holders.isEmpty ? "⌘ Space is unavailable. Try ⌥ Space or record your own."
                              : "Keep ⌘ Space for \(holders). Use ⌥ Space for Foundry or record your own.")
        } else if state.changingShortcut {
            BrandHeadline(lines: ["Setting up ⌘ Space"], lead: "You can still search while Foundry changes the shortcut.")
        } else if state.shortcutUnavailable {
            BrandHeadline(lines: ["Choose another shortcut"],
                          lead: "Foundry couldn’t register \(hotkey.readableName). Select Change to record a new shortcut.")
        } else if state.didLaunch {
            BrandHeadline(lines: ["Search from any app"], lead: "Press \(hotkey.readableName) whenever you need Foundry again.")
        } else {
            BrandHeadline(lines: ["Your search shortcut"],
                          lead: "Press \(hotkey.readableName), type an app’s name and press Return.")
        }
    }

    @ViewBuilder
    private var shortcutStatus: some View {
        if state.spotlightHoldsCommandSpace {
            Button("Open Keyboard Settings") { state.openSpotlightShortcutSettings() }
                .buttonStyle(BrandSecondaryButtonStyle())
        } else if let error = panel.settings.hotkeyError ?? panel.settings.settingsPersistenceError {
            StatusLine(kind: .problem, text: "\(error)")
        } else if state.needsShortcutChoice && !state.commandSpaceHolders.isEmpty {
            Button("Change who uses ⌘ Space…") { confirmingShortcut = true }
                .buttonStyle(BrandSecondaryButtonStyle())
        } else if state.changingShortcut {
            StatusLine(kind: .working, text: "Changing shortcuts")
        } else if let failed = state.takeovers.first(where: { $0.status == .failed }) {
            StatusLine(kind: .problem, text: "Couldn’t change \(failed.name)’s shortcut.")
        } else if state.didLaunch {
            Button("Try search again") { state.trySearch() }
                .buttonStyle(BrandSecondaryButtonStyle())
        }
    }

    private func demonstratePress() async {
        defer { demoKeys.removeAll() }
        do {
            try await Task.sleep(for: .milliseconds(700))
            for key in BoardKey.macBook.joined().flatMap({ [$0] + $0.below }) where key.isLit(modifiers: chord.modifiers, keyCode: chord.keyCode) {
                demoKeys.insert(key.id)
                try await Task.sleep(for: .milliseconds(100))
            }
            try await Task.sleep(for: .milliseconds(180))
        } catch {}
    }

    // MARK: Bring your stuff

    private var bringYourStuffStep: some View {
        page {
            Reveal(index: 0) {
                BrandHeadline(lines: ["Bring your snippets"], lead: "Copy saved snippets into Foundry. The originals stay in place.")
            }
            Reveal(index: 1) {
                BrandList {
                    ForEach(Array(state.importSources.enumerated()), id: \.element.id) { index, source in
                        if index > 0 { BrandDivider() }
                        importRow(source)
                    }
                }
            }
            .padding(.top, Self.listGap)
        }
    }

    private func importRow(_ source: ImportSource) -> some View {
        HStack(spacing: 16) {
            switch source.kind {
            case .alfred:
                BrandRowText(title: "Alfred", detail: String(localized: "\(source.available ?? 0) snippets"))
            case .raycast:
                BrandRowText(title: "Raycast", detail: String(localized: "Export snippets from Raycast, then choose the file."))
            }
            if let imported = source.imported {
                StatusLine(kind: .done, text: "\(imported) imported")
            } else {
                Button(source.kind == .alfred ? "Import" : "Choose File…") { importSnippets(from: source.kind) }
                    .buttonStyle(BrandSecondaryButtonStyle())
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func importSnippets(from kind: ImportSource.Kind) {
        guard kind == .raycast else { return state.importSnippets(from: kind) }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.importSnippets(from: .raycast, file: url)
    }

    // MARK: Done

    private var doneStep: some View {
        let receipt = state.receipt
        return page {
            Reveal(index: 0) {
                BrandHeadline(lines: ["\(receipt.first ?? "")"], lead: "Choose what you see when you open Foundry.")
            }
            Reveal(index: 1) {
                BrandList {
                    HStack(spacing: 16) {
                        BrandRowText(title: "Home layout", detail: String(localized: panel.settings.windowMode.detail))
                        Picker("Home layout", selection: Binding(get: { panel.settings.windowMode }, set: panel.settings.setWindowMode)) {
                            ForEach(WindowMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    if panel.settings.launchAtLoginAvailable {
                        BrandDivider()
                        Toggle(isOn: Binding(get: { state.startsAtLogin }, set: { state.startsAtLogin = $0 })) {
                            BrandRowText(title: "Launch at login", detail: String(localized: "Keep your shortcut available after a restart."))
                        }
                        .toggleStyle(BrandToggleStyle())
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                    }
                    if panel.settings.showMenuBarIcon {
                        BrandDivider()
                        HStack(spacing: 12) {
                            Image(nsImage: MarkTiles.menuBarImage).foregroundStyle(Brand.text).accessibilityHidden(true)
                            BrandRowText(title: "Open Foundry or Settings from the menu bar")
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                    }
                }
            }
            .padding(.top, Self.listGap)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(receipt.dropFirst(), id: \.self) { line in
                    StatusLine(kind: .done, text: "\(line)")
                }
                if let error = panel.settings.settingsPersistenceError {
                    StatusLine(kind: .problem, text: "\(error)")
                }
            }
            .padding(.top, 16)
        }
    }

    private var hotkeyKeys: [String] {
        let modifiers = HotkeyFormatter.modifierString(shownShortcut.modifiers)
        return modifiers.map(String.init) + [String(shownShortcut.displayName.dropFirst(modifiers.count))]
    }

    private var heldKeys: [String] {
        HotkeyFormatter.modifierString(keyboard.heldModifiers).map(String.init)
    }

    // MARK: Footer

    /// The same geometry on every step: progress left, Back and the one
    /// primary action right.
    private var footer: some View {
        HStack(spacing: 24) {
            ProgressTiles(current: state.step.rawValue, count: OnboardingStep.allCases.count)
            Spacer()
            if state.canGoBack {
                Button("Back") { state.back() }
                    .buttonStyle(BrandQuietButtonStyle())
                    .keyboardShortcut(.leftArrow, modifiers: [])
            }
            if state.step == .welcome || state.step == .bringYourStuff {
                Button("Skip setup") { state.abandon() }
                    .buttonStyle(BrandQuietButtonStyle())
            }
            if state.step == .shortcut && !state.didLaunch && !state.needsShortcutChoice && !state.changingShortcut {
                Button("Skip trial") { state.advance() }
                    .buttonStyle(BrandQuietButtonStyle())
            }
            Button(primaryTitle) {
                if state.step == .shortcut && state.needsShortcutChoice {
                    state.useOptionSpace()
                } else if state.step == .welcome || (state.step == .shortcut && !state.didLaunch) {
                    state.trySearch()
                } else {
                    state.advance()
                }
            }
            .buttonStyle(BrandPrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(keyboard.isRecording || (state.step == .shortcut && state.didLaunch && state.changingShortcut))
        }
        .frame(height: BrandPrimaryButtonStyle.height)
        .padding(.horizontal, Self.margin)
        .padding(.bottom, 36)
    }

    private var primaryTitle: LocalizedStringKey {
        switch state.step {
        case .welcome: "Try search"
        case .shortcut where state.needsShortcutChoice: "Use ⌥ Space"
        case .shortcut where state.openedWithoutLaunch && !state.didLaunch: "Try search again"
        case .shortcut where !state.didLaunch: "Try search"
        case .done: "Open Foundry"
        default: "Continue"
        }
    }
}

private extension FoundryHotkey {
    var readableName: String { HotkeyFormatter.spoken(displayName) }
}

private struct RecordingDot: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: FoundryTheme.Radius.tile, style: .continuous)
            .fill(Brand.accent)
            .frame(width: 8, height: 8)
            .phaseAnimator(active && reduceMotion == false ? [1, 0.25] : [1]) { dot, opacity in
                dot.opacity(opacity)
            } animation: { _ in FoundryTheme.Motion.pulse }
    }
}

private struct StatusLine: View {
    enum Kind { case done, working, problem }
    let kind: Kind
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            switch kind {
            case .done:
                Image(systemName: "checkmark").foregroundStyle(Brand.accent)
            case .working:
                ProgressView().controlSize(.mini)
            case .problem:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(FoundryTheme.warning)
            }
            Text(text).foregroundStyle(kind == .problem ? Brand.text : Brand.muted)
        }
        .font(Brand.rowDetail)
        .frame(height: FoundryTheme.Control.line)
    }
}

/// The launcher chord as one field, recorded in place the way Raycast does it.
private struct ShortcutField: View {
    let recording: Bool
    let suggested: Bool
    let keys: [String]
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Text(suggested ? "Suggested" : "Shortcut")
                    .foregroundStyle(Brand.muted)
                HStack(spacing: 4) {
                    ForEach(keys.indices, id: \.self) { BrandKbd(key: keys[$0]) }
                    if recording {
                        HStack(spacing: 8) {
                            RecordingDot(active: true)
                            Text(keys.isEmpty ? "Press the new shortcut" : "Now a key")
                        }
                        .padding(.leading, keys.isEmpty ? 0 : 6)
                        .foregroundStyle(Brand.text)
                    }
                }
                Text(recording ? "Cancel" : "Change")
                    .foregroundStyle(hovering ? Brand.text : Brand.muted)
                    .padding(.horizontal, 8)
            }
            .font(Brand.quiet)
            .tracking(Brand.bodyTracking)
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .frame(height: FoundryTheme.Control.row)
            .background(BrandRowSurface(radius: 8, lifted: hovering))
            .overlay {
                RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
                    .strokeBorder(Brand.accent, lineWidth: 1)
                    .opacity(recording ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Brand.Motion.state, value: recording)
        .accessibilityLabel(recording ? Text("Recording a new shortcut") : Text("Shortcut \(HotkeyFormatter.spoken(keys.joined()))"))
        .accessibilityHint(recording ? "Cancel recording" : "Records a new shortcut")
    }
}

private struct StepBlur: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View { content.blur(radius: radius) }
}
