import AppKit
import Foundation
import SwiftUI
import FoundryDomain
import FoundryServices

// Panel lifecycle: open, close, shutdown, and termination.
extension CommandPanelState {
    func resetForOpen() {
        let span = diagnostics.startSpan("panel.resetForOpen")
        defer { diagnostics.endSpan(span) }
        detachActiveAction()
        isPanelOpen = true
        refreshLoginNudge()
        checkForUpdateIfDue()
        if localState.get(\.onboardingCompletedVersion) != nil, localState.get(\.firstRunHintShown) == false {
            localState.set(\.firstRunHintShown, true)
            searchHint = Self.firstRunHint
        }
        let shouldRestore = lastClosedAt.map { now().timeIntervalSince($0) < settings.popToRootAfterSeconds } ?? false
        session.isSearchLoading = false
        clipboardHistory.start()
        if shouldRestore && !isHome && mode != .scriptOutput {
            if mode == .agents { agents.start() }
            if mode == .search && session.results.isEmpty { session.refreshResults() }
            session.isShowingActions = false
            session.selectedActionID = nil
            return
        }
        mode = .search
        router.resetTransientFeatures()
        clipboardHistory.reset()
        snippets.resetTransientState()
        quickAI.resetTransientState()
        session.resetHome()
    }

    func updateHomePolling() {
        guard isPanelOpen, mode == .search else { return }
        if isHome && (settings.windowMode != .compact || session.isBrowsingHome) {
            widgetBoard.start()
            if widgetBoard.config.enabled.contains(.agents) {
                agents.start()
            } else {
                agents.stopPolling()
            }
        } else if widgetBoard.isRunning {
            router.stopTransientPolling()
        }
    }

    func panelWillClose(afterExecution: Bool = false) {
        detachActiveAction()
        cancelPrompt()
        pendingDropURLs = nil
        isPanelOpen = false
        session.isCommandHeld = false
        if searchHint == Self.firstRunHint { searchHint = nil }
        lastClosedAt = afterExecution ? nil : now()
        session.homeRefreshID = UUID()
        session.isSearchLoading = false
        session.isHomeLoading = false
        if session.resultsQuery != session.query {
            session.results = []
            session.selectedResultID = nil
        }
        searchCoordinator.cancel()
        widgetBoard.stop()
        router.resetTransientFeatures()
        clipboardHistory.stop()
        clipboardHistory.reset()
        snippets.resetTransientState()
        agents.stopPolling()
        ClipboardImagePreview.releaseCachedImages()
        AIFormattedText.releaseCachedMarkdown()
    }

    func shutdown() {
        isPanelOpen = false
        searchCoordinator.cancel()
        settings.cancelCatalogTask()
        quickAI.shutdown()
        aiSettings.shutdown()
        cancelActiveAction()
        clipboardHistory.stop()
        widgetBoard.stop()
        agents.stop()
        fileShelf.shutdown()
    }

    func prepareForTermination() async {
        registry.flushUsage()
        await clipboardHistory.shutdown()
        shutdown()
    }
}
