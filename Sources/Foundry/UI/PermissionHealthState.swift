import AppKit
@preconcurrency import ApplicationServices
import Foundation
import Observation

enum PermissionKind: String, CaseIterable, Identifiable {
    case accessibility
    case screenRecording
    case automation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        case .automation: "Automation"
        }
    }

    var purpose: String {
        switch self {
        case .accessibility: "Paste into apps, expand snippets, and arrange windows."
        case .screenRecording: "Read text from anywhere on the screen."
        case .automation: "Read Notes and browser tabs. macOS asks the first time you use them."
        }
    }

    var symbol: String {
        switch self {
        case .accessibility: "accessibility"
        case .screenRecording: "text.viewfinder"
        case .automation: "gearshape.2"
        }
    }

    var settingsURL: URL {
        switch self {
        case .accessibility: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .screenRecording: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        case .automation: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
        }
    }
}

enum PermissionStatus: Equatable {
    case granted
    case notGranted
    case askedOnUse

    var label: String {
        switch self {
        case .granted: "Allowed"
        case .notGranted: "Not allowed"
        case .askedOnUse: "Asked when needed"
        }
    }
}

@MainActor
@Observable
final class PermissionHealthState {
    private(set) var statuses: [PermissionKind: PermissionStatus] = [:]
    private let accessibilityTrusted: (() -> Bool)?
    private let screenCaptureAllowed: (() -> Bool)?
    private let asyncAccessibilityTrusted: (@Sendable () -> Bool)?
    private let asyncScreenCaptureAllowed: (@Sendable () -> Bool)?
    private let localState: LocalStateStore
    private let prompt: () -> Void
    private let open: (URL) -> Void
    private let requestScreenCapture: () -> Void
    private var poll: Timer?
    private var refreshTask: Task<Void, Never>?

    init(
        accessibilityTrusted: (() -> Bool)? = nil,
        localState: LocalStateStore = .shared,
        prompt: @escaping () -> Void = { PermissionHealthState.promptForAccessibility() },
        open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        screenCaptureAllowed: (() -> Bool)? = nil,
        requestScreenCapture: @escaping () -> Void = { _ = CGRequestScreenCaptureAccess() }
    ) {
        self.localState = localState
        self.prompt = prompt
        self.open = open
        self.requestScreenCapture = requestScreenCapture
        if accessibilityTrusted == nil && screenCaptureAllowed == nil {
            self.accessibilityTrusted = nil
            self.screenCaptureAllowed = nil
            self.asyncAccessibilityTrusted = { AXIsProcessTrusted() }
            self.asyncScreenCaptureAllowed = { CGPreflightScreenCaptureAccess() }
            self.statuses = Self.statusesDictionary(accessibilityTrusted: false, screenCapture: false)
        } else {
            self.accessibilityTrusted = accessibilityTrusted ?? { AXIsProcessTrusted() }
            self.screenCaptureAllowed = screenCaptureAllowed ?? { CGPreflightScreenCaptureAccess() }
            self.asyncAccessibilityTrusted = nil
            self.asyncScreenCaptureAllowed = nil
            refresh()
        }
    }

    init(
        asyncAccessibilityTrusted: @escaping @Sendable () -> Bool,
        asyncScreenCaptureAllowed: @escaping @Sendable () -> Bool,
        localState: LocalStateStore = .shared,
        prompt: @escaping () -> Void = { PermissionHealthState.promptForAccessibility() },
        open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        requestScreenCapture: @escaping () -> Void = { _ = CGRequestScreenCaptureAccess() }
    ) {
        self.accessibilityTrusted = nil
        self.screenCaptureAllowed = nil
        self.asyncAccessibilityTrusted = asyncAccessibilityTrusted
        self.asyncScreenCaptureAllowed = asyncScreenCaptureAllowed
        self.localState = localState
        self.prompt = prompt
        self.open = open
        self.requestScreenCapture = requestScreenCapture
        self.statuses = Self.statusesDictionary(accessibilityTrusted: false, screenCapture: false)
    }

    nonisolated static func promptForAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    nonisolated static func status(for kind: PermissionKind, accessibilityTrusted: Bool, screenCapture: Bool = false) -> PermissionStatus {
        switch kind {
        case .accessibility: accessibilityTrusted ? .granted : .notGranted
        case .screenRecording: screenCapture ? .granted : .notGranted
        case .automation: .askedOnUse
        }
    }

    nonisolated private static func statusesDictionary(accessibilityTrusted: Bool, screenCapture: Bool) -> [PermissionKind: PermissionStatus] {
        Dictionary(uniqueKeysWithValues: PermissionKind.allCases.map {
            ($0, status(for: $0, accessibilityTrusted: accessibilityTrusted, screenCapture: screenCapture))
        })
    }

    func status(for kind: PermissionKind) -> PermissionStatus {
        statuses[kind] ?? .notGranted
    }

    func refresh() {
        if let asyncAccessibilityTrusted, let asyncScreenCaptureAllowed {
            guard refreshTask == nil else { return }
            refreshTask = Task { [weak self] in
                let next = await Task.detached(priority: .utility) {
                    let trusted = asyncAccessibilityTrusted()
                    let screen = asyncScreenCaptureAllowed()
                    return Self.statusesDictionary(accessibilityTrusted: trusted, screenCapture: screen)
                }.value
                guard let self else { return }
                self.refreshTask = nil
                guard Task.isCancelled == false else { return }
                if next != self.statuses {
                    self.statuses = next
                }
            }
            return
        }
        let trusted = accessibilityTrusted?() ?? false
        let screen = screenCaptureAllowed?() ?? false
        let next = Self.statusesDictionary(accessibilityTrusted: trusted, screenCapture: screen)
        if next != statuses { statuses = next }
    }

    func waitForPendingRefreshForTesting() async {
        await refreshTask?.value
    }

    func request(_ kind: PermissionKind) {
        switch kind {
        case .accessibility:
            let granted = accessibilityTrusted?() ?? (status(for: .accessibility) == .granted)
            guard granted == false else { break }
            if localState.get(\.accessibilityPrompted) {
                open(kind.settingsURL)
            } else {
                localState.set(\.accessibilityPrompted, true)
                prompt()
            }
        case .screenRecording:
            let granted = screenCaptureAllowed?() ?? (status(for: .screenRecording) == .granted)
            guard granted == false else { break }
            if localState.get(\.screenRecordingPrompted) {
                open(kind.settingsURL)
            } else {
                localState.set(\.screenRecordingPrompted, true)
                requestScreenCapture()
            }
        case .automation:
            open(kind.settingsURL)
        }
        refresh()
    }

    func startPolling() {
        refresh()
        guard poll == nil else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stopPolling() {
        poll?.invalidate()
        poll = nil
        refreshTask?.cancel()
        refreshTask = nil
    }
}
