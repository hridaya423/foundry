import AppKit
import SwiftUI
import XCTest
import QuickLookUI
@testable import Foundry
import FoundryDomain
import FoundryServices

@MainActor
final class PanelKeyboardTests: XCTestCase {

    private struct HomeProvider: CommandProvider {
        let id = "test.home"
        let home: [CommandResult]
        func search(_ request: CommandSearchRequest) async throws -> [CommandResult] { [] }
        func defaultResults() async throws -> [CommandResult] { home }
    }

    private func result(
        _ id: String,
        title: String = "Result",
        payload: ResultPayload = .command,
        primary: any ResultAction = OpenHomeAction()
    ) -> CommandResult {
        CommandResult(
            id: id,
            title: title,
            subtitle: nil,
            icon: CommandIcon(fallback: "T"),
            payload: payload,
            primaryAction: CommandAction(id: id + ".primary", title: "Open", behavior: primary),
            secondaryActions: []
        )
    }

    private func appResult(_ id: String, title: String) -> CommandResult {
        CommandResult(
            id: id,
            title: title,
            subtitle: nil,
            icon: CommandIcon(fallback: "A"),
            payload: .app(identity: id),
            primaryAction: CommandAction(id: id + ".open", title: "Open", behavior: OpenAppAction(path: "/Applications/\(title).app", name: title)),
            secondaryActions: []
        )
    }

    private func makeState(providers: [any CommandProvider] = []) -> CommandPanelState {
        let diagnostics = DiagnosticsService()
        let config = ConfigService(
            diagnostics: diagnostics,
            url: FileManager.default.temporaryDirectory.appendingPathComponent("foundry-kbd-\(UUID().uuidString).json")
        )
        let registry = CommandRegistry(
            providers: providers,
            usageRanking: UsageRankingStore.scratch(diagnostics),
            diagnostics: diagnostics,
            configService: config
        )
        return CommandPanelState.isolated(
            registry: registry,
            actionRunner: ActionRunner.isolated(diagnostics: diagnostics),
            diagnostics: diagnostics,
            config: config,
            snippetStore: FileSnippetStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("foundry-kbd-snippets-\(UUID().uuidString).json"))
        )
    }

    func testHomeRevealsTheFirstRowBeforeMovingAndCollapsesOnEscape() async {
        let rows = [result("first"), result("second")]
        let state = makeState(providers: [HomeProvider(home: rows)])
        defer { state.shutdown() }
        state.resetForOpen()
        XCTAssertTrue(state.compactCollapsed)
        XCTAssertFalse(state.session.isHomeLoading)
        state.moveSelectionDown()
        XCTAssertFalse(state.compactCollapsed)
        let filled = await waitUntilTrue { state.session.selectedResultID == "first" }
        XCTAssertTrue(filled)
        state.moveSelectionDown()
        XCTAssertEqual(state.session.selectedResultID, "second")
        XCTAssertTrue(state.handleEscape())
        XCTAssertTrue(state.compactCollapsed)
        XCTAssertFalse(state.handleEscape())
    }

    func testReturnAndActionShortcutsCannotRunAHiddenRow() async {
        let state = makeState()
        defer { state.shutdown() }
        state.settings.setWindowMode(.compact)
        let row = result("test.hidden", primary: OpenSettingsAction())
        state.session.results = [row]
        state.session.selectedResultID = row.id
        var openedSettings = false
        let shell = RecordingShellPort()
        shell.onOpenSettings = { openedSettings = true }
        state.shell = shell
        XCTAssertFalse(state.performActionShortcut(ActionShortcut(key: "d", modifiers: [.command])) {})
        let dismissed = await state.executeSelectedResult()
        XCTAssertFalse(dismissed)
        XCTAssertFalse(openedSettings)
        XCTAssertFalse(state.compactCollapsed)
    }

    func testBrowsingDoesNotStickAfterTypingReopeningOrCancellingADrop() {
        let state = makeState()
        defer { state.shutdown() }
        state.resetForOpen()
        state.moveSelectionDown()
        state.session.query = "hey"
        XCTAssertFalse(state.compactCollapsed)
        state.session.query = ""
        XCTAssertTrue(state.compactCollapsed)
        state.handleDroppedFiles([URL(fileURLWithPath: #filePath)])
        XCTAssertFalse(state.compactCollapsed)
        XCTAssertTrue(state.showsInlineDrop)
        XCTAssertFalse(state.showsHomeWidgets)
        XCTAssertLessThan(state.panelHeight, FoundryTheme.Panel.expandedHeight)
        XCTAssertTrue(state.handleEscape())
        XCTAssertTrue(state.compactCollapsed)
        state.moveSelectionDown()
        state.panelWillClose()
        state.resetForOpen()
        XCTAssertTrue(state.compactCollapsed)
    }

    func testHomeHeightTracksOnlyVisibleWidgetsAndShelfFiles() {
        let state = makeState()
        defer { state.shutdown() }
        for widget in state.widgetBoard.config.enabled where widget != .agents {
            state.widgetBoard.remove(widget)
        }
        XCTAssertTrue(state.visibleWidgets.isEmpty)
        XCTAssertEqual(state.panelHeight, FoundryTheme.Panel.headerHeight)
        state.fileShelf.add(urls: [URL(fileURLWithPath: #filePath)])
        XCTAssertTrue(state.showsHomeWidgets)
        XCTAssertGreaterThan(state.panelHeight, FoundryTheme.Panel.headerHeight)
        state.widgetBoard.remove(.agents)
        for widget in [WidgetKind.calendar, .clock, .system, .disk] { state.widgetBoard.add(widget) }
        XCTAssertEqual(state.visibleWidgets, [.calendar, .clock, .system, .disk])
        let withFiles = state.panelHeight
        state.fileShelf.add(urls: [URL(fileURLWithPath: #filePath).deletingLastPathComponent()])
        XCTAssertEqual(state.panelHeight, withFiles)
        state.fileShelf.clear()
        XCTAssertEqual(state.visibleWidgets, [.calendar, .clock, .system, .disk])
        XCTAssertLessThan(state.panelHeight, withFiles)
        XCTAssertEqual(state.panelHeight, FoundryTheme.Panel.headerHeight + FoundryTheme.Panel.widgetHeight + FoundryTheme.Panel.widgetInset)
        state.session.query = "calc"
        XCTAssertFalse(state.showsHomeWidgets)
        XCTAssertEqual(state.panelHeight, FoundryTheme.Panel.expandedHeight)
    }

    func testSearchShowsNineCompleteRowsAndFooterActionsFollowTheSelection() async throws {
        let state = makeState()
        defer { state.shutdown() }
        state.session.query = "h"
        _ = await state.searchCoordinator.waitForCurrentSearch()
        let app = appResult("app.home", title: "Home")
        state.session.results = [app]
        state.session.selectedResultID = app.id
        let height = state.panelHeight - FoundryTheme.Panel.headerHeight - FoundryTheme.Panel.footerHeight
        for selected in [true, false] {
            let row = ResultRow(result: app, isSelected: selected, kindLabel: "Application")
            let measured = NSHostingView(rootView: row.frame(width: FoundryTheme.Panel.width)).fittingSize.height
            XCTAssertEqual(height - 2 * FoundryTheme.Panel.resultMargin, 9 * measured)
        }
        XCTAssertEqual(FoundryTheme.Panel.resultLeading + FoundryTheme.Panel.resultIcon + FoundryTheme.Spacing.sm, 50)
        var didRun = false
        let actions = state.searchFooterActions(isWindowLayoutQuery: false) { didRun = true }
        try XCTUnwrap(actions.first?.perform)()
        XCTAssertTrue(didRun)
        try XCTUnwrap(actions.last?.perform)()
        XCTAssertTrue(state.session.isShowingActions)
    }

    func testHomeMatchesRaycastsWidthAndKeepsItsHeightWithFourWidgets() {
        let state = makeState()
        defer { state.shutdown() }
        for widget in state.widgetBoard.config.enabled { state.widgetBoard.remove(widget) }
        for widget in [WidgetKind.disk, .system, .loadAverage] { state.widgetBoard.add(widget) }
        XCTAssertEqual(state.visibleWidgets, [.disk, .system, .loadAverage])
        XCTAssertEqual(FoundryTheme.Panel.width, 750)
        XCTAssertEqual(FoundryTheme.Panel.expandedHeight, 474)
        XCTAssertEqual(state.panelHeight, 136)
        state.widgetBoard.add(.clock)
        XCTAssertEqual(state.visibleWidgets.count, 4)
        XCTAssertEqual(state.panelHeight, 136)
        state.fileShelf.add(urls: [URL(fileURLWithPath: #filePath)])
        XCTAssertEqual(state.panelHeight, 184)
    }

    func testShelfPreviewsShowTheNewestFilesAndOpenTheChosenOne() throws {
        let state = makeState()
        defer { state.shutdown() }
        let folder = TestScratch.directory()
        let files = (1...8).map { folder.appendingPathComponent("Draft \($0).txt") }
        state.fileShelf.add(urls: files)
        let previews = state.fileShelf.homeFiles
        XCTAssertEqual(previews.map(\.url), Array(files.suffix(3).reversed()))
        let last = try XCTUnwrap(previews.first)
        state.router.openFileShelf(selecting: last)
        XCTAssertEqual(state.mode, .fileShelf)
        XCTAssertEqual(state.fileShelf.selectedFiles, [last])
        state.fileShelf.remove(id: last.id)
        XCTAssertEqual(state.fileShelf.homeFiles.map(\.url), [files[6], files[5], files[4]])
    }

    func testHomeNeverRunsTheOldSelectionWhenTypingStarts() async {
        let row = result("first")
        let state = makeState(providers: [HomeProvider(home: [row])])
        defer { state.shutdown() }
        state.resetForOpen()
        state.moveSelectionDown()
        let filled = await waitUntilTrue { state.session.selectedResultID == row.id }
        XCTAssertTrue(filled)
        state.session.query = "new"
        XCTAssertNil(state.session.selectedResult)
        state.session.query = ""
        XCTAssertTrue(state.compactCollapsed)
        state.moveSelectionDown()
        XCTAssertEqual(state.session.selectedResultID, row.id)
    }

    func testFullListRefreshesWhenReopenedAtHome() async {
        let row = result("first")
        let state = makeState(providers: [HomeProvider(home: [row])])
        defer { state.shutdown() }
        state.settings.setWindowMode(.expanded)
        state.resetForOpen()
        let filled = await waitUntilTrue { state.session.selectedResultID == row.id }
        XCTAssertTrue(filled)
        state.panelWillClose()
        state.session.results = []
        state.resetForOpen()
        XCTAssertEqual(state.session.selectedResultID, row.id)
        XCTAssertEqual(state.session.results.first?.id, row.id)
    }

    func testReopeningAnInterruptedSearchRestartsTheQuery() async {
        let state = makeState(providers: [BuiltInCommandProvider()])
        defer { state.shutdown() }
        state.resetForOpen()
        state.session.query = "widgets"
        state.panelWillClose()
        state.resetForOpen()
        let restored = await waitUntilTrue { state.session.selectedResult?.title == "Edit Home Widgets" }
        XCTAssertTrue(restored)
    }

    func testFastReturnAfterAnEditNeverRunsThePreviousQuery() async {
        let state = makeState(providers: [BuiltInCommandProvider()])
        defer { state.shutdown() }
        state.resetForOpen()
        state.session.query = "clipboard history"
        let ready = await waitUntilTrue { state.session.selectedResultID == "foundry.clipboard-history" }
        XCTAssertTrue(ready)
        state.session.query = "file shelf"
        _ = await state.executeSelectedResult()
        XCTAssertEqual(state.mode, .fileShelf)
    }

    func testReopeningDuringAnEditDiscardsThePreviousQueryResults() async {
        let state = makeState(providers: [BuiltInCommandProvider()])
        defer { state.shutdown() }
        state.resetForOpen()
        state.session.query = "clipboard history"
        let ready = await waitUntilTrue { state.session.selectedResultID == "foundry.clipboard-history" }
        XCTAssertTrue(ready)
        state.session.query = "file shelf"
        state.panelWillClose()
        state.resetForOpen()
        let restored = await waitUntilTrue { state.session.selectedResultID == "foundry.file-shelf" }
        XCTAssertTrue(restored)
    }

    func testCompletedSearchReopensAtHomeAndStopsPollingWhileHidden() {
        let state = makeState()
        defer { state.shutdown() }
        state.resetForOpen()
        XCTAssertTrue(state.widgetBoard.isRunning)
        state.session.query = "cal"
        XCTAssertFalse(state.widgetBoard.isRunning)
        state.panelWillClose(afterExecution: true)
        state.resetForOpen()
        XCTAssertTrue(state.compactCollapsed)
        XCTAssertTrue(state.session.query.isEmpty)
        XCTAssertTrue(state.widgetBoard.isRunning)
        state.settings.setWindowMode(.compact)
        XCTAssertFalse(state.widgetBoard.isRunning)
        state.moveSelectionDown()
        XCTAssertTrue(state.widgetBoard.isRunning)
        state.panelWillClose()
        state.widgetBoard.remove(.battery)
        state.widgetBoard.add(.clock)
        XCTAssertFalse(state.widgetBoard.isRunning)
    }

    func testWidgetCommandOpensItsSettingsFromSearch() async throws {
        let state = makeState(providers: [BuiltInCommandProvider()])
        defer { state.shutdown() }
        state.session.query = "widgets"
        let found = await waitUntilTrue { state.session.selectedResultID == "foundry.widgets" }
        XCTAssertTrue(found)
        let shell = RecordingShellPort()
        var opened = false
        shell.onOpenSettings = { opened = true }
        state.shell = shell
        _ = await state.executeSelectedResult()
        XCTAssertTrue(opened)
        XCTAssertEqual(state.pendingSettingsDeepLink, .widgets)
    }

    // MARK: Escape ordering — Raycast semantics

    func testEscapeClearsQueryBeforeClosing() {
        let state = makeState()
        state.mode = .search
        state.session.query = "saf"

        XCTAssertTrue(state.handleEscape(), "first Esc should clear the query, not close")
        XCTAssertEqual(state.session.query, "")
        XCTAssertFalse(state.handleEscape(), "second Esc with an empty query closes the panel")
        state.shutdown()
    }

    func testEscapeClearsFeatureFilterBeforeGoingHome() {
        let state = makeState()
        state.mode = .clipboardHistory
        state.clipboardHistory.query = "a"
        XCTAssertTrue(state.handleEscape())
        XCTAssertEqual(state.mode, .clipboardHistory)
        XCTAssertEqual(state.clipboardHistory.query, "")
        XCTAssertTrue(state.handleEscape())
        XCTAssertEqual(state.mode, .search)
        state.shutdown()
    }

    private func listState(count: Int) -> CommandPanelState {
        let state = makeState()
        state.session.query = "x"
        state.session.results = (0..<count).map { result("test.r\($0)") }
        state.session.selectedResultID = "test.r0"
        return state
    }

    func testShelfCommandASelectsAllAndSpaceIsQuickLook() {
        let state = makeState()
        state.fileShelf.add(urls: [URL(fileURLWithPath: #filePath), URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")])
        state.mode = .fileShelf
        state.fileShelf.select(id: state.fileShelf.files[0].id)
        XCTAssertTrue(state.spaceTogglesQuickLook())
        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "a", modifiers: [.command]), dismiss: {}))
        XCTAssertEqual(state.fileShelf.selectedFiles.count, 2)
    }

    func testConsecutiveMediaPastesFormABatchWithoutChangingOrdinaryText() {
        let state = makeState()
        defer { state.shutdown() }
        let first = "https://example.com/audio.mp3?key=a%2Fb"
        let second = "https://youtu.be/clip"
        XCTAssertTrue(state.pasteText(first))
        XCTAssertTrue(state.pasteText(second))
        XCTAssertEqual(state.session.query, first + " " + second)
        state.session.query = "inter"
        XCTAssertTrue(state.pasteText("national"))
        XCTAssertEqual(state.session.query, "international")
        state.session.query = first
        XCTAssertTrue(state.pasteText("&source=example"))
        XCTAssertEqual(state.session.query, first + "&source=example")
    }

    func testMediaPastesRespectTheActiveEditorAndItsSelection() {
        let state = makeState()
        defer { state.shutdown() }
        let editor = NSTextView(frame: .zero)
        let first = "https://example.com/clip.mp4"
        let second = "https://youtu.be/another"
        state.session.query = first
        editor.string = first
        editor.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertFalse(state.pasteText(second, into: editor))
        editor.setSelectedRange(NSRange(location: first.utf16.count, length: 0))
        XCTAssertFalse(state.pasteText("?source=app", into: editor))
        XCTAssertTrue(state.pasteText(second, into: editor))
        XCTAssertEqual(editor.string, first + " " + second)
        state.mode = .quickAI
        XCTAssertFalse(state.pasteText(first, into: editor))
    }

    func testFeatureFootersRunTheDisplayedActionsAndHideEmptyOutput() {
        let state = makeState()
        defer { state.shutdown() }
        let view = CommandPanelView(state: state, dismiss: {})
        state.mode = .scriptOutput
        state.scriptOutput = ScriptOutput(title: "Done", text: "")
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["esc"])
        view.surfaceSpec.actions.last?.perform?()
        XCTAssertEqual(state.mode, .search)

        state.mode = .emojiPicker
        let previous = state.emojiPicker.skinTone
        view.surfaceSpec.actions.first { $0.keys == "⌘T" }?.perform?()
        XCTAssertNotEqual(state.emojiPicker.skinTone, previous)
        state.emojiPicker.setSkinTone(previous)

        state.mode = .translator
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["⌘S", "esc"])
        let target = state.translator.targetLanguage
        view.surfaceSpec.actions.first?.perform?()
        XCTAssertEqual(state.translator.sourceLanguage, target)
    }

    func testQuickAIFooterOffersSendOnlyWithInputAndStopWhileWorking() {
        let state = makeState()
        defer { state.shutdown() }
        let view = CommandPanelView(state: state, dismiss: {})
        state.mode = .quickAI
        state.quickAI.quickAIQuery = "  "
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["⌘N", "esc"])
        state.quickAI.quickAIQuery = "ready"
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["↵", "⌘N", "esc"])
        state.quickAI.isQuickAILoading = true
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["⌘.", "⌘N", "esc"])
        XCTAssertTrue(view.surfaceSpec.actions.allSatisfy { $0.perform != nil })
    }

    func testConversionFooterCannotStartASecondRunAndCanCancelTheCurrentOne() {
        let state = makeState()
        defer { state.shutdown() }
        let view = CommandPanelView(state: state, dismiss: {})
        state.mode = .fileConversion
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["esc"])
        let conversion = state.fileConversion
        conversion.setSource(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png"))
        XCTAssertTrue(conversion.canConvert)
        conversion.isConverting = true
        conversion.status = "Running"
        conversion.convert()
        XCTAssertEqual(conversion.status, "Running")
        XCTAssertEqual(view.surfaceSpec.actions.map(\.keys), ["⌘.", "esc"])
        view.surfaceSpec.actions.first?.perform?()
        XCTAssertFalse(conversion.isConverting)
        XCTAssertEqual(conversion.phase, .cancelled)
    }

    func testMediaFooterOnlyShowsUsableActionsAndRunsThem() {
        let state = makeState()
        defer { state.shutdown() }
        state.mode = .mediaDownloads
        func footer() -> [FooterActionSpec] { state.mediaFooterActions(dismiss: {}) }
        XCTAssertEqual(footer().map(\.keys), ["⌘K"])
        footer().first?.perform?()
        XCTAssertTrue(state.session.isShowingActions)
        state.session.isShowingActions = false
        let id = UUID()
        state.mediaDownloads.start(id: id, sourceURL: "https://example.org/clip.mp4")
        state.mediaDownloads.selectedID = id
        XCTAssertEqual(footer().map(\.keys), ["⌘.", "⌘K"])
        state.mediaDownloads.fail(id: id, message: "Failed")
        XCTAssertEqual(String(localized: footer()[0].label), "Retry")
        state.mediaDownloads.composerText = "unrecognized"
        XCTAssertEqual(String(localized: footer()[0].label), "Download")
        footer().first?.perform?()
        XCTAssertNotNil(state.mediaDownloads.composerMessage)
    }

    func testMediaActionsFollowTheSelectedDownload() {
        let state = makeState()
        state.mode = .mediaDownloads
        XCTAssertEqual(state.featureActions(dismiss: {})?.actions.map(\.id), ["feature.open-folder", "feature.change-folder"])
        let failed = UUID()
        state.mediaDownloads.start(id: failed, sourceURL: "https://example.com/b.mp4")
        state.mediaDownloads.fail(id: failed, message: "nope")
        state.moveSelectionDown()
        let ids = state.featureActions(dismiss: {})?.actions.map(\.id) ?? []
        XCTAssertEqual(ids.first, "feature.retry")
        XCTAssertEqual(ids.last, "feature.remove")
        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "\u{7f}", modifiers: [.command]), dismiss: {}))
        XCTAssertTrue(state.mediaDownloads.items.isEmpty)
    }

    func testControlNAndPMoveSelection() {
        let state = listState(count: 3)
        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "n", modifiers: [.control]), dismiss: {}))
        XCTAssertEqual(state.session.selectedResultID, "test.r1")
        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "p", modifiers: [.control]), dismiss: {}))
        XCTAssertEqual(state.session.selectedResultID, "test.r0")
        state.shutdown()
    }

    func testCommandArrowsJumpToEndsAndPagesMoveSeven() {
        let state = listState(count: 20)
        state.moveSelection(.last)
        XCTAssertEqual(state.session.selectedResultID, "test.r19")
        state.moveSelection(.first)
        XCTAssertEqual(state.session.selectedResultID, "test.r0")
        state.moveSelection(.pageDown)
        XCTAssertEqual(state.session.selectedResultID, "test.r7")
        state.moveSelection(.pageUp)
        XCTAssertEqual(state.session.selectedResultID, "test.r0")
        state.shutdown()
    }

    func testCommandDigitOpensFavorite() {
        let state = makeState()
        let favorites = (0..<3).map { result("test.fav\($0)") }
        state.session.favoriteResults = favorites
        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "3", modifiers: [.command]), dismiss: {}))
        XCTAssertEqual(state.session.selectedResultID, "test.fav2")
        XCTAssertFalse(state.performModeShortcut(ActionShortcut(key: "4", modifiers: [.command]), dismiss: {}))
        state.session.query = "x"
        XCTAssertFalse(state.performModeShortcut(ActionShortcut(key: "1", modifiers: [.command]), dismiss: {}))
        state.shutdown()
    }

    func testSelectionChangeAnnounces() {
        let state = listState(count: 3)
        var heard: [String] = []
        state.session.announce = { heard.append($0) }
        state.moveSelectionDown()
        XCTAssertEqual(heard, ["Result, 2 of 3"])
        state.shutdown()
    }

    func testCommandKOpensActionsInClipboardMode() {
        let pasteboard = TestClipboardPasteboard()
        let diagnostics = DiagnosticsService()
        let config = ConfigService(diagnostics: diagnostics,
            url: FileManager.default.temporaryDirectory.appendingPathComponent("foundry-kbd-\(UUID().uuidString).json"))
        let clipboard = ClipboardHistoryState(pasteboard: pasteboard, persistence: nil, configuration: config.current.clipboard)
        let registry = CommandRegistry(providers: [], usageRanking: UsageRankingStore.scratch(diagnostics), diagnostics: diagnostics,
            configService: config)
        let state = CommandPanelState.isolated(registry: registry, actionRunner: ActionRunner.isolated(diagnostics: diagnostics), diagnostics: diagnostics,
            config: config, clipboardHistory: clipboard)
        let item = ClipboardHistoryItem(payload: .text("https://foundry.app"))
        pasteboard.snapshotValue = PasteboardSnapshot(types: [.string], payload: item.payload, sourceBundleIdentifier: "com.example")
        pasteboard.changeCountValue += 1
        clipboard.captureIfChanged()
        clipboard.select(id: clipboard.visibleItems[0].id)
        state.mode = .clipboardHistory

        state.toggleActions {}
        XCTAssertTrue(state.session.isShowingActions)
        XCTAssertEqual(state.session.selectedActions.map(\.title),
            ["Paste", "Copy", "Open Link", "Pin", "Remove", "Clear History…"])
        XCTAssertEqual(state.session.actionShortcuts["feature.copy"]?.display, "⌘↵")
        XCTAssertEqual(state.session.actionShortcuts["feature.clear"]?.display, "⇧⌘⌫")

        state.moveSelectionDown()
        XCTAssertEqual(state.session.selectedActionID, "feature.copy")
        XCTAssertEqual(clipboard.selectedItem?.id, clipboard.visibleItems[0].id, "arrows move the action list, not the history")

        XCTAssertTrue(state.handleEscape())
        XCTAssertFalse(state.session.isShowingActions)
        XCTAssertNil(state.session.featureActions)
        XCTAssertEqual(state.mode, .clipboardHistory)
        state.shutdown()
    }

    func testCopyingAClipboardItemConfirmsAfterThePanelCloses() {
        let pasteboard = TestClipboardPasteboard()
        let diagnostics = DiagnosticsService()
        let config = ConfigService(diagnostics: diagnostics,
            url: FileManager.default.temporaryDirectory.appendingPathComponent("foundry-kbd-\(UUID().uuidString).json"))
        let clipboard = ClipboardHistoryState(pasteboard: pasteboard, persistence: nil, configuration: config.current.clipboard)
        let registry = CommandRegistry(providers: [], usageRanking: UsageRankingStore.scratch(diagnostics), diagnostics: diagnostics,
            configService: config)
        let state = CommandPanelState.isolated(registry: registry, actionRunner: ActionRunner.isolated(diagnostics: diagnostics), diagnostics: diagnostics,
            config: config, clipboardHistory: clipboard)
        let shell = RecordingShellPort()
        var notices: [ActionFeedback] = []
        shell.onTransientNotice = { notices.append($0) }
        state.shell = shell
        pasteboard.snapshotValue = PasteboardSnapshot(types: [.string], payload: .text("ship it\nsecond line"), sourceBundleIdentifier: nil)
        pasteboard.changeCountValue += 1
        clipboard.captureIfChanged()
        clipboard.select(id: clipboard.visibleItems[0].id)
        state.mode = .clipboardHistory
        var dismissed = false

        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "\r", modifiers: [.command]), dismiss: { dismissed = true }))

        XCTAssertTrue(dismissed)
        XCTAssertEqual(notices, [.success("Copied ship it")])
        state.shutdown()
    }

    func testSnippetActionsListInsertFirstAndDeleteLast() {
        let state = makeState()
        state.snippets.newSnippet()
        state.mode = .snippets
        state.toggleActions {}
        let titles = state.session.selectedActions.map(\.title)
        XCTAssertEqual(titles.first, "Insert")
        XCTAssertEqual(titles.last, "Delete…")
        XCTAssertTrue(titles.contains("Duplicate"))
        let before = state.snippets.items.count
        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "d", modifiers: [.command]), dismiss: {}))
        XCTAssertEqual(state.snippets.items.count, before + 1)
        state.shutdown()
    }

    func testCommandNCreatesASnippetReadyForItsTitle() {
        let state = makeState()
        state.mode = .snippets

        XCTAssertTrue(state.performModeShortcut(ActionShortcut(key: "n", modifiers: [.command]), dismiss: {}))

        XCTAssertEqual(state.snippets.items.count, 1)
        XCTAssertEqual(state.snippets.freshSnippetID, state.snippets.selectedID)
        state.shutdown()
    }

    func testDroppingOnTheShelfShelvesAndTheChooserFollowsArrowsAndReturn() throws {
        let state = makeState()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("a.txt"), second = dir.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)

        state.mode = .fileShelf
        state.handleDroppedFiles([first])
        XCTAssertNil(state.pendingDropURLs, "the shelf takes its own drops without asking")
        XCTAssertEqual(state.fileShelf.files.map(\.url), [first])

        state.handleDroppedFiles([URL(string: "https://foundry.app")!])
        XCTAssertEqual(state.actionFeedback, .failure("Only files can go on the shelf. Drop them from Finder."))

        state.showHome()
        state.handleDroppedFiles([second])
        XCTAssertEqual(state.dropSelection, 0)
        state.moveSelectionDown()
        XCTAssertEqual(state.dropChoices[state.dropSelection], .convert)
        XCTAssertTrue(state.resolveSelectedDrop())
        XCTAssertNil(state.pendingDropURLs)
        XCTAssertEqual(state.mode, .fileConversion)
        state.shutdown()
    }

    func testShelfHeaderCountsFilesAndSelection() {
        XCTAssertEqual(FileShelfView.headerTitle(selected: 0, total: 1), "1 File")
        XCTAssertEqual(FileShelfView.headerTitle(selected: 0, total: 3), "3 Files")
        XCTAssertEqual(FileShelfView.headerTitle(selected: 2, total: 3), "2 of 3 Selected")
    }

    func testDeveloperToolsPrimaryOutputIsTheFirstRow() {
        let state = makeState()
        state.developerTools.selectedTool = .base
        state.developerTools.baseInput = "255"
        XCTAssertEqual(state.developerTools.primaryOutput, state.developerTools.baseRows.first?.value)
        state.developerTools.baseInput = ""
        XCTAssertNil(state.developerTools.primaryOutput)
        state.shutdown()
    }

    func testEscapeClosesSnippetArgumentPromptFirst() {
        let state = makeState()
        state.mode = .snippets
        state.pendingSnippetArguments = SnippetArgumentRequest(names: ["name"], copyOnly: false)
        XCTAssertTrue(state.handleEscape())
        XCTAssertNil(state.pendingSnippetArguments)
        XCTAssertEqual(state.mode, .snippets)
        state.shutdown()
    }

    func testEscapeClearsQuickAIComposerBeforeLeaving() {
        let state = makeState()
        state.mode = .quickAI
        state.quickAI.quickAIQuery = "draft"
        XCTAssertTrue(state.handleEscape())
        XCTAssertEqual(state.quickAI.quickAIQuery, "")
        XCTAssertEqual(state.mode, .quickAI)
        XCTAssertTrue(state.handleEscape())
        XCTAssertEqual(state.mode, .search)
        state.shutdown()
    }

    // MARK: What you see is what you navigate

    func testNavigableRowsMatchWhatTheViewRendersAtHome() {
        let state = makeState()
        state.settings.setWindowMode(.expanded)
        // Non-suggestible app rows are filtered out of Home's Recent strip by
        // the view; navigation must not land on them.
        let hiddenApp = appResult("app.hidden", title: "HiddenApp")
        let command = result("test.command", title: "Some Command")
        state.session.results = [hiddenApp, command]

        let navigableIDs = state.session.navigableResults.map(\.id)
        XCTAssertFalse(navigableIDs.contains("app.hidden"), "non-suggestible app should not be navigable")
        XCTAssertTrue(navigableIDs.contains("test.command"))

        state.session.selectedResultID = nil
        state.moveSelectionDown()
        XCTAssertEqual(state.session.selectedResultID, "test.command")
        state.shutdown()
    }

    func testFileShelfRowIsNotNavigableWhenShelfHoldsFiles() {
        let state = makeState()
        state.session.results = [
            result("foundry.file-shelf", title: "File Shelf"),
            result("test.command", title: "Some Command")
        ]
        state.fileShelf.add(urls: [URL(fileURLWithPath: "/tmp/x.txt")])
        state.session.query = ""

        XCTAssertFalse(state.session.navigableResults.map(\.id).contains("foundry.file-shelf"))
        state.shutdown()
    }

    // MARK: Quick Look — Space, ⌘Y, Esc ordering

    private func fileResult(_ id: String = "file./tmp/doc.pdf") -> CommandResult {
        result(id, title: "doc.pdf", payload: .file(URL(fileURLWithPath: "/tmp/doc.pdf")),
               primary: OpenFileWithAppAction(path: "/tmp/doc.pdf", appPath: ""))
    }

    func testClosingUnusedPreviewDoesNotCreatePanel() throws {
        try XCTSkipIf(QLPreviewPanel.sharedPreviewPanelExists())
        QuickLookPanelController().close()
        XCTAssertFalse(QLPreviewPanel.sharedPreviewPanelExists())
    }

    func testPromptBlocksResultShortcuts() {
        let state = makeState()
        defer { state.shutdown() }
        let file = fileResult()
        state.session.results = [file, result("next")]
        state.session.selectedResultID = file.id
        state.pendingPrompt = PendingPrompt(spec: .confirmation(title: "Clear history?", confirmLabel: "Clear"), resume: { _ in })
        state.session.favoriteResults = [result("favorite")]
        XCTAssertFalse(state.performModeShortcut(ActionShortcut(key: "1", modifiers: [.command]), dismiss: {}))
        XCTAssertFalse(state.spaceTogglesQuickLook())
        XCTAssertFalse(state.performModeShortcut(ActionShortcut(key: "n", modifiers: [.control]), dismiss: {}))
        XCTAssertEqual(state.session.selectedResultID, file.id)
    }

    func testReopeningAfterScriptOutputReturnsHome() {
        let state = makeState()
        defer { state.shutdown() }
        state.router.open(.scriptOutput(title: "Test", text: "Output"))
        XCTAssertNotNil(state.scriptOutput)
        state.panelWillClose()
        state.resetForOpen()
        XCTAssertTrue(state.isHome)
    }

    func testSpaceTogglesQuickLookForSelectedFile() {
        let state = makeState()
        state.settings.setWindowMode(.expanded)
        let shell = RecordingShellPort()
        var previewed: URL?
        shell.onQuickLook = { previewed = $0 }
        state.shell = shell
        state.mode = .search
        let file = fileResult()
        state.session.results = [file]
        state.session.selectedResultID = file.id

        XCTAssertTrue(state.spaceTogglesQuickLook())
        XCTAssertEqual(previewed, URL(fileURLWithPath: "/tmp/doc.pdf"))
        state.shutdown()
    }

    func testSpaceTypesNormallyWithoutAFileSelection() {
        let state = makeState()
        state.settings.setWindowMode(.expanded)
        let shell = RecordingShellPort()
        state.shell = shell
        state.mode = .search
        let command = result("test.command", title: "Some Command")
        state.session.results = [command]
        state.session.selectedResultID = command.id

        XCTAssertFalse(state.spaceTogglesQuickLook())
        state.shutdown()
    }

    func testEscapeClosesQuickLookBeforeThePanel() {
        let state = makeState()
        let shell = RecordingShellPort()
        var closes = 0
        shell.quickLookShowing = true
        shell.onCloseQuickLook = { closes += 1 }
        state.shell = shell
        state.mode = .search
        state.session.query = "doc"

        XCTAssertTrue(state.handleEscape())
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(state.session.query, "doc", "Esc closed the preview, not the query")
        state.shutdown()
    }

    func testQuickLookFollowsTheSelectedShelfFile() {
        let state = makeState()
        let shell = RecordingShellPort()
        var follows = 0
        shell.onQuickLookFollowSelection = { follows += 1 }
        state.shell = shell
        let files = [URL(fileURLWithPath: #filePath), URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]
        state.fileShelf.add(urls: files)
        state.mode = .fileShelf
        state.fileShelf.select(id: state.fileShelf.files[0].id)
        XCTAssertEqual(state.quickLookURL, state.fileShelf.files[0].url)
        follows = 0

        state.moveSelectionDown()
        XCTAssertEqual(follows, 1)
        XCTAssertEqual(state.quickLookURL, state.fileShelf.files[1].url)
        state.shutdown()
    }

    func testSelectionChangeFollowsThroughToQuickLook() {
        let state = makeState()
        state.settings.setWindowMode(.expanded)
        let shell = RecordingShellPort()
        var follows = 0
        shell.onQuickLookFollowSelection = { follows += 1 }
        state.shell = shell
        state.session.results = [fileResult("file./tmp/a.txt"), fileResult("file./tmp/b.txt")]

        state.session.selectedResultID = nil
        state.moveSelectionDown()
        XCTAssertEqual(follows, 1)
        state.shutdown()
    }

    // MARK: Meta actions only on durable results

    func testMetaActionsHiddenForEphemeralResults() {
        let state = makeState()
        let file = result("file./tmp/doc.pdf", title: "doc.pdf", payload: .file(URL(fileURLWithPath: "/tmp/doc.pdf")), primary: OpenFileWithAppAction(path: "/tmp/doc.pdf", appPath: ""))
        state.session.query = "doc"
        state.session.results = [file]
        state.session.selectedResultID = file.id

        let behaviors = state.session.selectedActions.map(\.behavior)
        XCTAssertFalse(behaviors.contains { $0 is ToggleFavoriteAction })
        XCTAssertFalse(behaviors.contains { $0 is OpenCommandSettingsAction })
        XCTAssertFalse(behaviors.contains { $0 is ResetRankingAction })
        state.shutdown()
    }

    func testMetaActionsPresentForCommands() {
        let state = makeState()
        let command = result("test.command", title: "Some Command")
        state.session.query = "some"
        state.session.results = [command]
        state.session.selectedResultID = command.id

        let behaviors = state.session.selectedActions.map(\.behavior)
        XCTAssertTrue(behaviors.contains { $0 is ToggleFavoriteAction })
        XCTAssertTrue(behaviors.contains { $0 is OpenCommandSettingsAction })
        state.shutdown()
    }

    // MARK: Footer truth

    func testPreferredActionTitleReflectsRealAction() {
        let state = makeState()
        let copy = CommandResult(
            id: "test.copy",
            title: "Random Number",
            subtitle: nil,
            icon: CommandIcon(fallback: "T"),
            payload: .command,
            primaryAction: CommandAction(id: "test.copy.primary", title: "Copy", behavior: CopyToClipboardAction("7")),
            secondaryActions: []
        )
        state.session.query = "rand"
        state.session.results = [copy]
        state.session.selectedResultID = copy.id
        XCTAssertEqual(state.session.preferredActionTitle, "Copy", "the footer must name the action ↵ actually runs")
        state.shutdown()
    }

    func testHomeOpensWithTheFirstVisibleRowSelected() async {
        // A non-suggestible app loads first but Home doesn't paint it; the
        // opening selection must land on a row the user can see.
        let hiddenApp = appResult("app.hidden", title: "HiddenApp")
        let command = result("test.command", title: "Some Command")
        let state = makeState(providers: [HomeProvider(home: [hiddenApp, command])])
        state.session.refreshHomeResults()
        let filled = await waitUntilTrue { state.session.results.isEmpty == false }
        XCTAssertTrue(filled)
        XCTAssertEqual(state.session.selectedResultID, "test.command")
        state.shutdown()
    }

    private func footer(_ state: CommandPanelState) -> [String] {
        state.searchFooterActions(isWindowLayoutQuery: false).map { "\($0.keys) \(String(localized: $0.label))" }
    }

    func testArrowsInFeatureModesNeverMoveTheHiddenRootList() {
        let state = makeState()
        state.settings.setWindowMode(.expanded)
        state.session.results = [result("test.one"), result("test.two")]
        state.session.selectedResultID = "test.one"
        for mode in [CommandPanelState.Mode.mediaDownloads, .developerTools, .quickAI, .agents] {
            state.mode = mode
            state.moveSelectionDown()
            XCTAssertEqual(state.session.selectedResultID, "test.one", "\(mode)")
        }
        state.mode = .search
        state.moveSelectionDown()
        XCTAssertEqual(state.session.selectedResultID, "test.two")
        state.shutdown()
    }

    func testActionsKeepTheRootQueryAndListDestructiveActionsLast() {
        let state = makeState()
        let file = CommandResult(id: "file.a", title: "Report.pdf", subtitle: nil, icon: CommandIcon(fallback: "F"),
            payload: .file(URL(fileURLWithPath: "/tmp/Report.pdf")),
            primaryAction: CommandAction(id: "file.open", title: "Open", behavior: OpenHomeAction()),
            secondaryActions: [
                CommandAction(id: "file.trash", title: "Move to Trash", behavior: MoveToTrashAction(path: "/tmp/Report.pdf")),
                CommandAction(id: "file.copy", title: "Copy Path", behavior: CopyToClipboardAction("/tmp/Report.pdf")),
            ])
        state.session.query = "rep"
        state.session.results = [file]
        state.session.selectedResultID = file.id
        state.session.toggleActions()
        XCTAssertEqual(state.session.query, "rep")
        let titles = state.session.selectedActions.map(\.title)
        XCTAssertEqual(titles.first, "Open")
        XCTAssertEqual(titles.last, "Move to Trash")
        state.shutdown()
    }

    func testFooterShowsNothingWhenNothingIsSelected() {
        let state = makeState()
        state.session.results = []
        state.session.selectedResultID = nil
        XCTAssertEqual(footer(state), [])
        state.shutdown()
    }

    func testFooterNamesTheSelectedResultsAction() {
        let state = makeState()
        state.session.results = [result("test.one")]
        state.session.selectedResultID = "test.one"
        XCTAssertEqual(footer(state), ["↵ Open", "⌘K Actions"])
        state.shutdown()
    }

    func testFooterShowsThePromptsVerbsWhileAPromptIsUp() {
        let state = makeState()
        state.session.results = [result("test.one")]
        state.session.selectedResultID = "test.one"
        state.pendingPrompt = PendingPrompt(
            spec: .confirmation(title: "Move to Trash?", confirmLabel: "Move to Trash", isDestructive: true),
            resume: { _ in })
        XCTAssertEqual(footer(state), ["↵ Move to Trash", "esc Cancel"])
        state.shutdown()
    }

    func testAnOpenActionsMenuOwnsTheFooterInEveryMode() {
        let state = makeState()
        XCTAssertNil(state.overlayFooterActions)
        state.mode = .clipboardHistory
        state.session.isShowingActions = true
        XCTAssertEqual(state.overlayFooterActions?.map { "\($0.keys) \(String(localized: $0.label))" }, ["↵ Run", "esc Back"])
        state.pendingPrompt = PendingPrompt(spec: .confirmation(title: "Clear history?", confirmLabel: "Clear"), resume: { _ in })
        XCTAssertEqual(state.overlayFooterActions?.map { "\($0.keys) \(String(localized: $0.label))" }, ["↵ Clear", "esc Cancel"])
        state.pendingPrompt = nil
        state.session.isShowingActions = false
        state.pendingDropURLs = [URL(fileURLWithPath: "/tmp/a.txt")]
        state.moveSelectionDown()
        XCTAssertEqual(state.overlayFooterActions?.map { "\($0.keys) \(String(localized: $0.label))" }, ["↵ Convert…", "esc Cancel"])
        state.shutdown()
    }

    func testAPromptThatReplacesAnotherStartsFromItsOwnFields() throws {
        let state = makeState()
        let frame = NSRect(x: 0, y: 0, width: FoundryTheme.Panel.width, height: FoundryTheme.Panel.expandedHeight)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: CommandPanelView(state: state) {})
        state.pendingPrompt = PendingPrompt(spec: .confirmation(title: "Move to Trash?", confirmLabel: "Move to Trash"), resume: { _ in })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        var answer: PanelPromptResult?
        state.pendingPrompt = PendingPrompt(
            spec: PanelPromptSpec(title: "Rename", fields: [.init(id: "name", placeholder: "Name", initial: "Sign-off"),
                .init(id: "keyword", placeholder: "Keyword", initial: ";sig")], confirmLabel: "Save"),
            resume: { answer = $0 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(window.firstResponder is NSTextView, "the first field takes focus")
        NSApp.sendAction(#selector(NSResponder.insertNewline(_:)), to: window.firstResponder, from: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(answer?.texts, ["Sign-off", ";sig"])
        state.shutdown()
    }

    // MARK: Home never blanks

    func testReopenInsidePopToRootWindowKeepsTheQueryAndItsResults() async {
        let command = result("test.homecmd", title: "Home Command")
        let state = makeState(providers: [HomeProvider(home: [command])])
        state.resetForOpen()
        state.moveSelectionDown()
        let filled = await waitUntilTrue { state.session.results.isEmpty == false }
        XCTAssertTrue(filled)
        state.session.query = "ho"
        state.session.results = [command]
        state.session.selectedResultID = command.id
        state.panelWillClose()

        state.resetForOpen()
        XCTAssertEqual(state.session.query, "ho")
        XCTAssertEqual(state.session.results.map(\.id), ["test.homecmd"])
        XCTAssertEqual(state.session.selectedResultID, "test.homecmd")
        state.shutdown()
    }

    func testNoResultsOffersNavigableFallbacks() async {
        let state = makeState()
        state.session.query = "zzzq"
        let filled = await waitUntilTrue { state.session.results.isEmpty == false }
        XCTAssertTrue(filled)
        XCTAssertTrue(state.session.navigableResults.contains { $0.title == "Ask AI about zzzq" })
        XCTAssertEqual(state.session.selectedResultID, state.session.navigableResults.first?.id)
        state.shutdown()
    }

    func testShiftTabDoesNothingInSearch() {
        var tabs = 0
        let coordinator = LauncherSearchField.Coordinator(text: .constant(""), onTab: { tabs += 1 })
        let field = NSTextField()
        let handled = coordinator.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(handled)
        XCTAssertEqual(tabs, 0)
        _ = coordinator.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(tabs, 1)
    }

    func testHomeSnapshotFillsSynchronouslyOnReopen() async {
        let command = result("test.homecmd", title: "Home Command")
        let provider = HomeProvider(home: [command])
        let state = makeState(providers: [provider])
        state.session.refreshHomeResults()
        let filled = await waitUntilTrue { state.session.results.isEmpty == false }
        XCTAssertTrue(filled, "home must populate from providers")
        let snapshotCount = state.session.results.count

        // Simulate open→close→reopen where the query never changed.
        state.session.results = []
        state.session.refreshHomeResults()
        XCTAssertEqual(state.session.results.count, snapshotCount, "the cached snapshot must paint Home synchronously")
        state.shutdown()
    }

    private func waitUntilTrue(_ condition: @escaping () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(16))
        }
        return condition()
    }

    func testControlChordReachesActionShortcutsBeforeTheFieldEditor() throws {
        let panel = FoundryPanel(contentRect: .zero, styleMask: [.nonactivatingPanel], backing: .buffered, defer: true)
        var received: ActionShortcut?
        panel.onActionShortcut = { received = $0; return true }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{18}", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        panel.sendEvent(event)
        XCTAssertEqual(received, ActionShortcut(key: "x", modifiers: [.control]))
    }

    private final class QueryRecorder: CommandProvider, @unchecked Sendable {
        let id = "test.recorder"
        private let lock = NSLock()
        private var seen: [String] = []
        var queries: [String] { lock.withLock { seen } }
        func search(_ request: CommandSearchRequest) async throws -> [CommandResult] {
            lock.withLock { seen.append(request.query) }
            return []
        }
    }

    func testFilePrefixAloneReachesSearchWithItsSpace() async {
        let recorder = QueryRecorder()
        let state = makeState(providers: [recorder])
        state.session.query = "f "
        let reached = await waitUntilTrue { recorder.queries.contains("f ") }
        XCTAssertTrue(reached, "bare `f ` lists recent files, so the prefix space must survive trimming: \(recorder.queries)")
        state.shutdown()
    }

    func testOpenAndCloseLeaveUnusedFeatureStatesUnbuilt() {
        let state = makeState()
        state.resetForOpen()
        state.panelWillClose()
        XCTAssertTrue(state.builtFeatures.isEmpty, "\(state.builtFeatures)")
        state.router.openTranslator()
        XCTAssertEqual(state.builtFeatures, [.translator])
        state.shutdown()
    }
}
