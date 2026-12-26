import AppKit
import Foundation
import SwiftUI
import FoundryDomain
import FoundryServices

// Keyboard dispatch: mode shortcuts, action shortcuts, paste, arrows.
extension CommandPanelState {
    var isHome: Bool {
        mode == .search && session.query.allSatisfy(\.isWhitespace)
    }

    private var isRestingHome: Bool {
        isHome && settings.windowMode != .expanded && !session.isBrowsingHome
            && !session.isShowingActions && pendingPrompt == nil
    }

    var compactCollapsed: Bool { isRestingHome && pendingDropURLs == nil }
    var showsInlineDrop: Bool { isRestingHome && pendingDropURLs != nil }

    var showsHomeWidgets: Bool {
        guard isHome, !showsInlineDrop, settings.windowMode != .compact || !compactCollapsed else { return false }
        return !fileShelf.files.isEmpty || !visibleWidgets.isEmpty
    }

    var visibleWidgets: [WidgetKind] {
        widgetBoard.homeWidgets.filter { $0 != .agents || !agents.visibleSessions.isEmpty }
    }

    var panelHeight: CGFloat {
        if showsInlineDrop {
            return FoundryTheme.Panel.headerHeight + FoundryTheme.Panel.dropChooserHeight(rows: dropChoices.count)
        }
        guard mode == .search else { return FoundryTheme.Panel.featureHeight }
        guard compactCollapsed else { return FoundryTheme.Panel.expandedHeight }
        guard showsHomeWidgets else { return FoundryTheme.Panel.headerHeight }
        let hasWidgets = !visibleWidgets.isEmpty
        let hasFiles = !fileShelf.files.isEmpty
        return FoundryTheme.Panel.headerHeight + FoundryTheme.Panel.widgetInset
            + (hasWidgets ? FoundryTheme.Panel.widgetHeight : 0)
            + (hasFiles ? FoundryTheme.Strip.shelfHeight : 0)
            + (hasWidgets && hasFiles ? FoundryTheme.Strip.gap : 0)
    }

    func toggleHomeResults() {
        guard isHome, settings.windowMode != .expanded else { return }
        session.isBrowsingHome.toggle()
        session.refreshResults()
    }

    func performModeShortcut(_ shortcut: ActionShortcut, dismiss: @escaping @MainActor () -> Void) -> Bool {
        guard pendingPrompt == nil else { return false }
        if shortcut.modifiers == [.control], let offset = ["n": 1, "p": -1][shortcut.key] {
            moveSelection(offset: offset)
            return true
        }
        if pendingDropURLs != nil {
            guard shortcut.modifiers == [.command], let digit = Int(shortcut.key), dropChoices.indices.contains(digit - 1) else { return false }
            resolveDrop(dropChoices[digit - 1])
            return true
        }
        guard shortcut.modifiers == [.command] || shortcut.modifiers == [.shift, .command] else { return false }
        if mode == .search, shortcut.modifiers == [.command], let digit = Int(shortcut.key) {
            return openFavorite(at: digit - 1, dismiss: dismiss)
        }
        if mode == .search {
            guard !compactCollapsed, shortcut.key == "y",
                  case let .file(url)? = session.selectedResult?.payload else { return false }
            shell?.quickLook(url)
            return true
        }
        if feature(for: mode)?.handleModeShortcut(shortcut, panel: self, dismiss: dismiss) == true { return true }
        let sendableDismiss: @MainActor @Sendable () -> Void = { dismiss() }
        guard let action = featureActions(dismiss: sendableDismiss)?.actions.first(where: { $0.behavior.shortcut == shortcut }),
              let run = (action.behavior as? PanelClosureAction)?.run else { return false }
        session.isShowingActions = false
        run()
        return true
    }

    @discardableResult
    func performActionShortcut(_ shortcut: ActionShortcut, dismiss: @escaping @MainActor () -> Void) -> Bool {
        guard mode == .search, !compactCollapsed, pendingDropURLs == nil, pendingPrompt == nil,
              !isActionInProgress, !searchCoordinator.isWaitingForFirstResults, let result = session.selectedResult,
              let actionID = session.actionShortcuts.first(where: { $0.value == shortcut })?.key,
              let action = session.selectedActions.first(where: { $0.id == actionID }) else { return false }
        Task { @MainActor in
            if await executeResult(result, action: action).shouldDismissPanel { dismiss() }
        }
        return true
    }

    var quickLookURL: URL? {
        if mode == .fileShelf { return fileShelf.selectedFile?.url }
        guard mode == .search, !compactCollapsed, case let .file(url)? = session.selectedResult?.payload else { return nil }
        return url
    }

    /// Space toggles Quick Look for a selected file result — returning true
    /// swallows the event so it never reaches the query field. ⌘Y takes
    /// the same path through `performModeShortcut`.
    func spaceTogglesQuickLook() -> Bool {
        guard pendingPrompt == nil, session.isShowingActions == false, let quickLookURL else { return false }
        shell?.quickLook(quickLookURL)
        return true
    }

    func pasteFromClipboard(into editor: NSTextView? = nil) -> Bool {
        if let editor {
            guard mode == .search || mode == .mediaDownloads, !session.isShowingActions,
                  editor.string.contains("/"), !editor.hasMarkedText() else { return false }
        }
        guard let text = NSPasteboard.general.string(forType: .string), text.isEmpty == false else { return false }
        return pasteText(text, into: editor)
    }

    func pasteText(_ text: String, into editor: NSTextView? = nil) -> Bool {
        guard pendingPrompt == nil, !session.isShowingActions else { return false }
        if let editor {
            guard mode == .search || mode == .mediaDownloads,
                  editor.string == (mode == .search ? session.query : mediaDownloads.composerText),
                  editor.selectedRange() == NSRange(location: editor.string.utf16.count, length: 0),
                  MediaDownloadProvider.needsSeparator(after: editor.string, before: text) else { return false }
            editor.insertText(" " + text, replacementRange: editor.selectedRange())
            return true
        }
        if mode == .search {
            session.query += MediaDownloadProvider.needsSeparator(after: session.query, before: text) ? " " + text : text
            return true
        }
        guard let feature = feature(for: mode) else { return false }
        feature.pasteText(text)
        return true
    }

    enum SelectionMove {
        case up, down, first, last, pageUp, pageDown
    }

    func moveSelection(_ move: SelectionMove) {
        let page = 7
        var far: Int { max(session.navigableResults.count, 10_000) }
        switch move {
        case .up: moveSelectionUp()
        case .down: moveSelectionDown()
        case .first: moveSelection(offset: -far)
        case .last: moveSelection(offset: far)
        case .pageUp: moveSelection(offset: -page)
        case .pageDown: moveSelection(offset: page)
        }
    }

    private func openFavorite(at index: Int, dismiss: @escaping @MainActor () -> Void) -> Bool {
        guard session.query.isEmpty, session.isShowingActions == false, (0..<8).contains(index),
              session.favoriteResults.indices.contains(index) else { return false }
        let favorite = session.favoriteResults[index]
        session.selectedResultID = favorite.id
        Task { @MainActor in
            if await executeResult(favorite).shouldDismissPanel { dismiss() }
        }
        return true
    }

    func moveSelectionDown() {
        moveSelection(offset: 1)
    }

    func moveSelectionUp() {
        moveSelection(offset: -1)
    }

    private func moveSelection(offset: Int) {
        if pendingDropURLs != nil {
            dropSelection = min(max(dropSelection + offset, 0), dropChoices.count - 1)
            return
        }
        if compactCollapsed {
            toggleHomeResults()
            return
        }
        if session.featureActions != nil { return session.moveSelection(offset: offset) }
        switch mode {
        case .fileConversion, .translator, .scriptOutput: return
        case .emojiPicker, .fileShelf, .snippets, .clipboardHistory, .mediaDownloads, .agents:
            feature(for: mode)?.handleMove(offset)
            return
        case .search, .developerTools, .quickAI:
            session.moveSelection(offset: offset)
        }
    }
}
