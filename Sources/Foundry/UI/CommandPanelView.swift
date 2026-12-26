import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FoundryDomain

struct CommandPanelView: View {
    @Bindable var state: CommandPanelState
    let dismiss: () -> Void

    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.foundryIncreaseContrast) private var increaseContrast
    @State private var isDropTargeted = false
    @State private var showsLoadingHairline = false

    private var selectedAnswer: CommandResult? {
        guard let selectedResult = state.session.selectedResult,
              selectedResult.payload.isAnswer else { return nil }
        return selectedResult
    }

    private var homeNotice: String? {
        if state.showsLoginNudge { return String(localized: "Foundry won’t open after a restart. Start it at login?") }
        if let update = state.availableUpdate { return String(localized: "Foundry \(update.version) is available.") }
        return state.showsWhatsNew ? WhatsNew.summary : nil
    }

    private var isHome: Bool {
        state.isHome && selectedAnswer == nil
    }

    private var nativeGlassEnabled: Bool {
        FoundryMaterialPolicy.currentRendering(reduceTransparency: reduceTransparency) == .nativeGlass
    }

    var body: some View {
        let base = VStack(spacing: 0) {
            FeatureHeader(
                showBack: state.mode != .search,
                onBack: state.showHome,
                showsHairline: state.mode != .search,
                content: { surfaceHeader },
                trailing: { surfaceHeaderTrailing }
            )
            .overlay(alignment: .bottom) {
                if showsLoadingHairline {
                    LoadingHairline()
                }
            }
            .task(id: state.mode == .search && (state.session.isSearchLoading || state.session.isHomeLoading)) {
                showsLoadingHairline = false
                guard state.mode == .search, state.session.isSearchLoading || state.session.isHomeLoading else { return }
                try? await Task.sleep(for: .milliseconds(150))
                guard Task.isCancelled == false else { return }
                showsLoadingHairline = true
            }

            if state.showsHomeWidgets {
                HomeAccessoryStrip(state: state, dismiss: dismiss)
                    .padding(.horizontal, FoundryTheme.Panel.widgetInset)
                    .padding(.bottom, state.compactCollapsed ? FoundryTheme.Panel.widgetInset : 4)
            }

            if state.showsInlineDrop {
                dropChooserSurface
            } else if !state.compactCollapsed {
                let spec = surfaceSpec
                surfaceContent
                    .id(spec.id)

                if state.mode == .search && trimmedQuery.isEmpty, let notice = homeNotice {
                    HStack(alignment: .center, spacing: 6) {
                        if state.showsLoginNudge {
                            InlineNotice(level: .info, text: LocalizedStringResource(stringLiteral: notice), symbol: "power",
                                actionTitle: "Turn On") { state.answerLoginNudge(turnOn: true) }
                        } else if let update = state.availableUpdate {
                            InlineNotice(level: .info, text: LocalizedStringResource(stringLiteral: notice), symbol: "arrow.down.circle",
                                actionTitle: "Download") {
                                NSWorkspace.shared.open(update.pageURL)
                                dismiss()
                            }
                        } else {
                            InlineNotice(level: .info, text: LocalizedStringResource(stringLiteral: notice),
                                symbol: "sparkles")
                        }
                        FoundryIconButton(systemName: "xmark", accessibilityLabel: String(localized: "Dismiss")) {
                            if state.showsLoginNudge {
                                state.answerLoginNudge(turnOn: false)
                            } else if state.availableUpdate != nil {
                                state.dismissUpdate()
                            } else {
                                state.dismissWhatsNew()
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                }
                panelFooter(actions: spec.actions)
            }
        }

        let decorated = base
            .background(FoundryBackdrop(intensity: state.settings.themeIntensity, isOpaque: reduceTransparency))
            .overlay(shellChrome)
            .clipShape(FoundryTheme.Panel.shape)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        let highlighted = decorated
            .environment(\.foundryHoverHighlightsArmed, state.session.hoverHighlightsArmed)
            .overlay(dropOverlay)

        let feedbackWrapped = highlighted.overlay(alignment: Alignment.bottom) {
            if let actionFeedback = state.actionFeedback {
                FoundryGlassSurface(role: .floatingOverlay, shape: Capsule()) {
                    Label {
                        Text(actionFeedback.message)
                    } icon: {
                        Image(systemName: actionFeedback.symbolName)
                    }
                        .font(FoundryTheme.body)
                        .foregroundStyle(actionFeedbackColor(actionFeedback))
                        .padding(.horizontal, 12)
                        .frame(minHeight: FoundryTheme.Control.compact)
                }
                    .padding(.bottom, state.compactCollapsed ? FoundryTheme.Spacing.md : 50)
                    .padding(.horizontal, 18)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }

        let animated = feedbackWrapped
            .overlay(alignment: .bottomTrailing) {
                Group {
                    if state.session.isShowingActions {
                        FoundryGlassSurface(role: .floatingOverlay, shape: RoundedRectangle(cornerRadius: FoundryTheme.Radius.popover, style: .continuous)) {
                            actionsSurface
                                .frame(width: 340)
                                .frame(maxHeight: 320)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .shadow(color: FoundryTheme.shadow, radius: 24, y: 10)
                        .padding(.trailing, 12)
                        .padding(.bottom, 46)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: FoundryTheme.Motion.enterScale, anchor: .bottomTrailing)))
                    }
                }
                .animation(overlayAnimation(state.session.isShowingActions), value: state.session.isShowingActions)
            }
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    if let prompt = state.pendingPrompt {
                        overlayScrim { state.cancelPrompt() }
                        FoundryGlassSurface(role: .floatingOverlay, shape: RoundedRectangle(cornerRadius: FoundryTheme.Radius.popover, style: .continuous)) {
                            PanelPromptOverlay(spec: prompt.spec) { result in
                                state.resolvePrompt(result)
                            }
                            .id(prompt.id)
                        }
                        .shadow(color: FoundryTheme.shadow, radius: 24, y: 10)
                        .padding(.bottom, 46)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: FoundryTheme.Motion.enterScale, anchor: .bottom)))
                    }
                }
                .animation(overlayAnimation(state.pendingPrompt != nil), value: state.pendingPrompt != nil)
            }
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    if state.pendingDropURLs != nil && !state.showsInlineDrop {
                        overlayScrim { state.pendingDropURLs = nil }
                        FoundryGlassSurface(role: .floatingOverlay, shape: RoundedRectangle(cornerRadius: FoundryTheme.Radius.popover, style: .continuous)) {
                            dropChooserSurface
                                .frame(width: 340)
                        }
                        .shadow(color: FoundryTheme.shadow, radius: 24, y: 10)
                        .padding(.bottom, 46)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: FoundryTheme.Motion.enterScale, anchor: .bottom)))
                    }
                }
                .animation(overlayAnimation(state.pendingDropURLs != nil), value: state.pendingDropURLs != nil)
            }
            .overlay(ConfettiBurst(trigger: state.confettiBurstID))

        return animated
            .onChange(of: state.mode) { _, _ in
                inputFocused = true
            }
            .onChange(of: state.session.focusToken) { _, _ in
                inputFocused = true
            }
            .onChange(of: state.session.results) { _, _ in
                // Fires when the commit carrying the new rows reaches the
                // render server — the closest readable signal to first paint.
                CATransaction.setCompletionBlock { [state] in
                    state.diagnostics.mark("results.paintCommitted")
                }
            }
            .onChange(of: state.session.selectedResultID) { _, _ in
                if case .snippet? = state.session.selectedResult?.payload {
                    state.snippets.reloadIfChanged()
                }
            }
            .onChange(of: state.widgetBoard.config.enabled.contains(.agents)) { _, _ in
                state.updateHomePolling()
            }
            .onChange(of: state.panelHeight) { _, height in
                state.shell?.panelHeightChanged(height)
            }
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted, perform: handleFileDrop)
            .onDeleteCommand {
                if state.mode == .fileShelf {
                    state.fileShelf.removeSelected()
                }
                if state.mode == .clipboardHistory {
                    state.clipboardHistory.removeSelected()
                }
            }
            .onAppear {
                inputFocused = true
            }
            .onMoveCommand { direction in
                switch direction {
                case .down:
                    state.moveSelectionDown()
                case .up:
                    state.moveSelectionUp()
                case .left:
                    if state.mode == .emojiPicker { state.emojiPicker.moveLeft() }
                case .right:
                    if state.mode == .emojiPicker { state.emojiPicker.moveRight() }
                default:
                    break
                }
            }
            .onExitCommand {
                if state.handleEscape() == false {
                    dismiss()
                }
            }
    }

    private var shellChrome: some View {
        ZStack {
            if needsVisibleBorder {
                FoundryTheme.Panel.shape
                    .strokeBorder(borderStroke, lineWidth: 1)
            }
            FoundryTheme.Panel.shape
                .strokeBorder(FoundryTheme.Backdrop.rim, lineWidth: 1)
        }
        .allowsHitTesting(false)
    }

    private var needsVisibleBorder: Bool {
        nativeGlassEnabled == false || increaseContrast
    }

    private var borderStroke: AnyShapeStyle {
        if reduceTransparency || increaseContrast {
            AnyShapeStyle(Color(nsColor: .separatorColor))
        } else {
            AnyShapeStyle(LinearGradient(
                colors: [FoundryTheme.stroke, FoundryTheme.fillTint, FoundryTheme.fillSubtle],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        }
    }

    private func overlayAnimation(_ shown: Bool) -> Animation? {
        reduceMotion ? nil : (shown ? FoundryTheme.Motion.overlayIn : FoundryTheme.Motion.overlayOut)
    }

    var surfaceSpec: (id: String, actions: [FooterActionSpec]) {
        var home: FooterActionSpec { .init(label: "Home", keys: "esc", perform: state.showHome) }
        var actions: FooterActionSpec {
            .init(label: "Actions", keys: "⌘K", perform: { state.toggleActions { dismiss() } })
        }
        func primary(_ label: LocalizedStringResource, perform: @escaping () -> Void) -> FooterActionSpec {
            .init(label: label, keys: "↵", emphasized: true, perform: perform)
        }
        func command(_ label: LocalizedStringResource, _ key: String, shift: Bool = false, emphasized: Bool = false) -> FooterActionSpec {
            let shortcut = ActionShortcut(key: key, modifiers: shift ? [.shift, .command] : [.command])
            return .init(label: label, keys: shortcut.display, emphasized: emphasized) {
                _ = state.performModeShortcut(shortcut) { dismiss() }
            }
        }

        switch state.mode {
        case .agents:
            guard state.agents.selectedSession != nil else { return ("agents", [home]) }
            return ("agents", [primary("Open") { _ = state.runPrimaryFeatureAction() }, home])
        case .quickAI:
            let chat = command("New Chat", "n")
            if state.quickAI.isQuickAILoading {
                return ("quickAI", [command("Stop", ".", emphasized: true), chat, home])
            }
            guard state.quickAI.quickAIQuery.contains(where: { !$0.isWhitespace }) else { return ("quickAI", [chat, home]) }
            return ("quickAI", [primary("Send") { Task { await state.quickAI.submit() } }, chat, home])
        case .emojiPicker:
            let tone = command("Skin Tone \(state.emojiPicker.skinTone)", "t")
            guard state.emojiPicker.selectedEmoji != nil else { return ("emoji", [tone, home]) }
            return ("emoji", [primary("Paste") { if state.pasteSelectedEmoji() { dismiss() } }, tone, home])
        case .fileConversion:
            let conversion = state.fileConversion
            if conversion.isConverting {
                return ("fileConversion", [.init(label: "Cancel", keys: "⌘.", emphasized: true, perform: conversion.cancel), home])
            }
            guard conversion.canConvert else { return ("fileConversion", [home]) }
            return ("fileConversion", [primary("Convert", perform: conversion.convert), home])
        case .fileShelf:
            guard state.fileShelf.selectedID != nil else { return ("shelf", [home]) }
            return ("shelf", [
                primary("Open") { _ = state.runPrimaryFeatureAction() },
                .init(label: "Quick Look", keys: "Space", perform: { _ = state.spaceTogglesQuickLook() }),
                actions
            ])
        case .clipboardHistory:
            guard state.clipboardHistory.selectedItem != nil else { return ("clipboard", [home]) }
            return ("clipboard", [
                primary("Paste") { if state.directPasteSelectedClipboardItem() { dismiss() } },
                command("Copy", "\r"), actions
            ])
        case .snippets:
            guard state.snippets.selectedItem != nil else { return ("snippets", [command("New Snippet", "n", emphasized: true), home]) }
            return ("snippets", [
                primary("Insert") { if state.insertOrCopySelectedSnippet() { dismiss() } },
                command("Copy", "\r"), actions
            ])
        case .translator:
            let swap = command("Swap", "s")
            guard !state.translator.result.isEmpty else { return ("translator", [swap, home]) }
            return ("translator", [command("Replace", "\r", emphasized: true), command("Copy", "c", shift: true), swap, home])
        case .developerTools:
            guard state.developerTools.primaryOutput != nil else { return ("developerTools", [home]) }
            return ("developerTools", [command("Copy", "\r", emphasized: true), home])
        case .mediaDownloads:
            return ("mediaDownloads", state.mediaFooterActions { dismiss() })
        case .scriptOutput:
            guard state.scriptOutput?.text.isEmpty == false else { return ("scriptOutput", [home]) }
            return ("scriptOutput", [command("Copy Output", "\r", emphasized: true), home])
        case .search:
            return (searchContentID, state.searchFooterActions(isWindowLayoutQuery: isWindowLayoutQuery, run: executeSelectedResult))
        }
    }

    @ViewBuilder
    private var surfaceHeader: some View {
        switch state.mode {
        case .agents:
            FeatureTitle(symbol: "sparkles.rectangle.stack", title: "Agents")
        case .quickAI:
            QuickAIHeaderControlsView(quickAI: state.quickAI, inputFocused: $inputFocused) {
                state.router.openQuickAI()
            }
        case .emojiPicker:
            HStack(spacing: 8) {
                featureSearchField("Search emoji and symbols…", text: emojiQueryBinding) {
                    if state.pasteSelectedEmoji() { dismiss() }
                }
                EmojiSkinToneMenu(state: state.emojiPicker)
            }
        case .fileConversion:
            FeatureTitle(symbol: "arrow.triangle.2.circlepath",
                         title: state.fileConversion.sourceURLs.count > 1 ? "Convert Files" : "Convert File")
        case .fileShelf:
            FeatureTitle(symbol: "tray.full", title: "File Shelf")
        case .clipboardHistory:
            featureSearchField("Search clipboard history…", text: clipboardQueryBinding) {
                if state.directPasteSelectedClipboardItem() { dismiss() }
            }
        case .snippets:
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(FoundryTheme.Glyph.sm)
                    .foregroundStyle(FoundryTheme.textTertiary)
                featureSearchField("Search snippets…", text: snippetsQueryBinding) {
                    if state.insertOrCopySelectedSnippet() { dismiss() }
                }
            }
        case .translator:
            FeatureTitle(symbol: "globe", title: "Translate")
        case .developerTools:
            FeatureTitle(symbol: "hammer", title: "Developer Tools", detail: state.developerTools.selectedTool.rawValue)
        case .mediaDownloads:
            featureSearchField("Paste media links…", text: Binding(
                get: { state.mediaDownloads.composerText },
                set: { state.mediaDownloads.composerText = $0; state.mediaDownloads.composerMessage = nil }
            )) {
                state.submitMediaLinks()
            }
        case .scriptOutput:
            FeatureTitle(symbol: "terminal", title: LocalizedStringResource(stringLiteral: state.scriptOutput?.title ?? "Script Output"))
        case .search:
            Image(systemName: state.session.isShowingActions ? "bolt" : "magnifyingglass")
                .font(FoundryTheme.glyph(15, weight: .regular))
                .foregroundStyle(FoundryTheme.textSecondary)
                .frame(width: FoundryTheme.Panel.resultIcon)
                .accessibilityHidden(true)
            searchField
        }
    }

    @ViewBuilder
    private var surfaceHeaderTrailing: some View {
        switch state.mode {
        case .search: searchHeaderControls
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var surfaceContent: some View {
        switch state.mode {
        case .agents:
            AgentShelfView(agents: state.agents, openSettings: { state.presentSettings(.agents) },
                open: { state.openAgentSession($0, dismiss: dismiss) })
        case .quickAI:
            QuickAISurfaceView(quickAI: state.quickAI, aiSettings: state.aiSettings, onOpenAISettings: { state.presentSettings(.ai) })
        case .emojiPicker:
            EmojiPickerView(state: state.emojiPicker) {
                if state.pasteSelectedEmoji() { dismiss() }
            }
        case .fileConversion:
            FileConversionView(state: state.fileConversion)
        case .fileShelf:
            FileShelfView(state: state.fileShelf, convertSelected: { selectedFiles in
                guard selectedFiles.isEmpty == false else { return }
                state.fileConversion.setSources(urls: selectedFiles.map(\.url))
                state.mode = .fileConversion
            }, extractText: state.extractTextFromShelfFile, decodeBarcode: state.decodeBarcodeFromShelfFile)
        case .clipboardHistory:
            ClipboardHistoryView(state: state.clipboardHistory, directPaste: {
                let staged = state.directPasteSelectedClipboardItem()
                if staged { dismiss() }
                return staged
            }, pause: state.settings.setClipboardPaused)
        case .snippets:
            ZStack {
                SnippetsView(state: state.snippets, expansionWarning: state.snippetExpansionWarning,
                    openSnippetSettings: { state.presentSettings(.snippets) }, insert: {
                    guard state.insertOrCopySelectedSnippet() else { return false }
                    dismiss()
                    return true
                }, copy: state.copySelectedSnippet, delete: state.confirmDeleteSnippet)
                if let request = state.pendingSnippetArguments {
                    SnippetArgumentPrompt(
                        names: request.names,
                        onCancel: state.cancelSnippetArguments,
                        onSubmit: { values in
                            if state.submitSnippetArguments(values) { dismiss() }
                        }
                    )
                }
            }
        case .translator:
            TranslatorView(state: state.translator, insert: {
                guard state.insertTranslation() else { return false }
                dismiss()
                return true
            }, targetAppName: state.actionRunner.directPasteService.targetName)
        case .developerTools:
            DeveloperToolsView(state: state.developerTools)
        case .mediaDownloads:
            MediaDownloadsView(
                manager: state.mediaDownloads,
                cancel: state.cancelDownload,
                retry: state.retryDownload,
                performHaptic: { state.performHaptic(.levelChange) },
                notify: state.showActionFeedback,
                siteIcons: state.settings.quicklinkSiteIcons
            )
        case .scriptOutput:
            ScrollView {
                Text(state.scriptOutput.map { $0.text.isEmpty ? String(localized: "The script printed nothing.") : $0.text } ?? "")
                    .font(FoundryTheme.mono)
                    .foregroundStyle(state.scriptOutput?.text.isEmpty == false ? FoundryTheme.textPrimary : FoundryTheme.textTertiary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
        case .search:
            searchContent
        }
    }

    private func featureSearchField(_ placeholder: String, text: Binding<String>, onSubmit: @escaping () -> Void = {}) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(FoundryTheme.title)
            .foregroundStyle(FoundryTheme.textPrimary)
            .focused($inputFocused)
            .onSubmit {
                if state.runSelectedFeatureAction() == false { onSubmit() }
            }
    }

    private var searchText: Binding<String> {
        state.session.isShowingActions ? $state.session.actionFilter : $state.session.query
    }

    private var searchField: some View {
        LauncherSearchField(
            text: searchText,
            placeholder: state.session.isShowingActions ? String(localized: "Search actions…")
                : state.searchHint ?? String(localized: "Search apps and commands…"),
            onTab: {
                guard state.session.isShowingActions == false else { return }
                state.router.openQuickAI(initialPrompt: state.session.query)
            },
            onReturn: {
                executeSelectedResult()
            },
            onMove: state.moveSelection
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .focused($inputFocused)
    }

    private var searchHeaderControls: some View {
        HStack(spacing: 0) {
            if !state.session.isShowingActions {
                Button {
                    state.router.openQuickAI(initialPrompt: state.session.query)
                } label: {
                    HStack(spacing: 5) {
                        Text("Ask AI")
                            .font(FoundryTheme.bodySecondary)
                        Image(systemName: "arrow.right.to.line")
                            .accessibilityHidden(true)
                            .font(FoundryTheme.caption)
                            .frame(width: 19, height: 17)
                            .overlay(RoundedRectangle(cornerRadius: FoundryTheme.Radius.badge).strokeBorder(FoundryTheme.stroke))
                    }
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .frame(height: FoundryTheme.Control.compact)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(FoundryQuietButtonStyle(highlightsOnHover: true))
                .accessibilityLabel("Ask AI")
                .help("Ask AI with Tab")
            }

            if searchText.wrappedValue.isEmpty == false {
                FoundryIconButton(
                    systemName: "xmark.circle.fill",
                    accessibilityLabel: "Clear search",
                    tint: FoundryTheme.textQuaternary
                ) {
                    searchText.wrappedValue = ""
                    inputFocused = true
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.7)))
            } else if state.isHome, state.settings.windowMode != .expanded, !state.session.isShowingActions, state.pendingDropURLs == nil {
                FoundryIconButton(
                    systemName: state.compactCollapsed ? "chevron.down" : "chevron.up",
                    accessibilityLabel: state.compactCollapsed ? String(localized: "Show results (↓)") : String(localized: "Hide results (Esc)"),
                    action: state.toggleHomeResults
                )
                .overlay(alignment: .topTrailing) {
                    if state.compactCollapsed, homeNotice != nil {
                        Circle().fill(FoundryTheme.brand).frame(width: 6, height: 6)
                            .accessibilityLabel(homeNotice ?? "")
                    }
                }
            }

            if state.isActionInProgress {
                FoundryIconButton(
                    systemName: "xmark.circle.fill",
                    accessibilityLabel: "Cancel current action",
                    tint: FoundryTheme.textQuaternary,
                    action: state.cancelCurrentAction
                )
                .help("Cancel current action")
            }
        }
        .zIndex(1)
        .padding(.leading, 6)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
    }

    private var searchContentID: String {
        if state.session.results.isEmpty { return "empty" }
        return "results"
    }

    @ViewBuilder
    private var searchContent: some View {
        if isWindowLayoutQuery {
            windowLayoutSurface
        } else if state.session.results.isEmpty {
            searchEmptyState
        } else if FileSearchProvider.fileQuery(state.session.query) != nil, case let .file(url)? = state.session.selectedResult?.payload {
            SplitPreviewLayout {
                resultsSurface
            } preview: {
                FilePreview(path: url.path)
            }
        } else if case let .snippet(snippetID)? = state.session.selectedResult?.payload,
                  let snippet = state.snippets.item(withID: snippetID) {
            SplitPreviewLayout {
                resultsSurface
            } preview: {
                SnippetPreview(snippet: snippet)
            }
        } else {
            resultsSurface
        }
    }

    @ViewBuilder
    private var searchEmptyState: some View {
        let hasQuery = trimmedQuery.isEmpty == false
        if let fileQuery = FileSearchProvider.fileQuery(state.session.query) {
            if state.session.isSearchLoading {
                Color.clear
            } else if fileQuery.isEmpty {
                FoundryEmptyState(symbol: "doc.text.magnifyingglass", title: "Search files",
                    message: "Type a file name. Add kind:image or kind:pdf to narrow it.")
            } else if fileQuery.count < 2 {
                FoundryEmptyState(symbol: "doc.text.magnifyingglass", title: "Search files", message: "Keep typing a file name.")
            } else {
                FoundryEmptyState(symbol: "doc.text.magnifyingglass", title: "No files found",
                    message: "No file names contain \u{201C}\(fileQuery)\u{201D}. Folders are set in Settings › File Search.")
            }
        } else if state.session.isHomeLoading && hasQuery == false {
            HomeSkeleton()
        } else if state.session.isSearchLoading {
            Color.clear
        } else if hasQuery {
            FoundryEmptyState(symbol: "magnifyingglass", title: "No results",
                message: "Nothing matches \u{201C}\(trimmedQuery)\u{201D}. Turn on fallbacks in Settings to search the web or ask AI.")
        } else {
            FoundryEmptyState(symbol: "command", title: "Start typing", message: "Find apps, commands, emoji, system tools, and shelf actions.")
        }
    }

    private var dropOverlay: some View {
        FoundryTheme.Panel.shape
            .fill(isDropTargeted ? FoundryTheme.fillSelected : Color.clear)
            .overlay(
            FoundryTheme.Panel.shape
                    .strokeBorder(isDropTargeted ? FoundryTheme.textQuaternary : Color.clear, style: StrokeStyle(lineWidth: 1.5, dash: [8, 7]))
            )
            .overlay {
                if isDropTargeted {
                    VStack(spacing: 10) {
                        Image(systemName: "tray.and.arrow.down.fill")
                            .font(FoundryTheme.Glyph.xl)
                        Text(state.mode == .fileShelf ? "Drop to add to the shelf" : "Drop to shelve, convert or compress")
                            .font(FoundryTheme.body)
                    }
                    .foregroundStyle(FoundryTheme.textPrimary)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .background(FoundryTheme.scrim)
                    .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.popover, style: .continuous))
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: FoundryTheme.Motion.enterScale)))
                }
            }
            .allowsHitTesting(false)
    }

    private func actionFeedbackColor(_ feedback: ActionFeedback) -> Color {
        switch feedback {
        case .info:
            FoundryTheme.textSecondary
        case .success:
            FoundryTheme.success
        case .failure:
            FoundryTheme.destructive
        }
    }

    private var resultsSurface: some View {
        SearchResultsSurface(
            state: state,
            execute: execute,
            onMoreLayouts: {
                state.session.query = "window"
                inputFocused = true
            }
        )
    }

    private var displayedResults: [CommandResult] {
        state.session.searchListResults
    }

    private var isWindowLayoutQuery: Bool {
        state.mode == .search && FoundryDomain.WindowLayoutQuery.isOverview(state.session.query)
    }

    private var windowLayoutSurface: some View {
        WindowLayoutManager(
            results: windowLayoutResults,
            selectedResultID: state.session.selectedResultID,
            isLoading: state.session.isSearchLoading,
            onSelect: execute,
            onHover: { result in
                state.session.select(resultID: result.id)
            }
        )
    }

    private var windowLayoutResults: [CommandResult] {
        let order: [FoundryDomain.WindowPlacement] = isWindowLayoutQuery
            ? FoundryDomain.WindowLayoutGroup.allCases.flatMap(\.placements)
            : FoundryDomain.WindowPlacement.homeDefaults
        return Self.layoutResults(from: displayedResults, for: order)
    }

    fileprivate static func layoutResults(from results: [CommandResult], for order: [FoundryDomain.WindowPlacement]) -> [CommandResult] {
        var byPlacement: [FoundryDomain.WindowPlacement: CommandResult] = [:]
        byPlacement.reserveCapacity(order.count)
        for result in results {
            guard let action = result.primaryAction.behavior as? TileWindowAction,
                  byPlacement[action.placement] == nil else { continue }
            byPlacement[action.placement] = result
        }
        return order.compactMap { byPlacement[$0] }
    }

    private func execute(_ result: CommandResult) {
        state.session.select(resultID: result.id)
        executeSelectedResult()
    }

    func executeSelectedResult() {
        // A pending prompt owns Return — the field's onSubmit or the
        // Confirm button's .defaultAction resolves it.
        guard state.pendingPrompt == nil else { return }
        Task { @MainActor in
            if await state.executeSelectedResult() {
                dismiss()
            }
        }
    }

    private func panelFooter(actions: [FooterActionSpec]) -> some View {
        PanelFooter(
            actions: state.overlayFooterActions ?? actions,
            leadingAccessory: state.mode == .quickAI ? AnyView(QuickAIModelMenu(quickAI: state.quickAI, aiSettings: state.aiSettings,
                openAISettings: { state.presentSettings(.ai) })) : nil,
            openSettings: state.router.openSettings,
            openWelcomeGuide: state.router.openWelcomeGuide
        ) {
            if state.mode == .agents {
                Text("\(state.agents.sessions.count(where: \.status.isActive)) active")
                    .font(FoundryTheme.caption.monospacedDigit())
                    .foregroundStyle(FoundryTheme.textTertiary)
            }
            if state.mode == .mediaDownloads, let status = MediaDownloadsView.statusText(for: state.mediaDownloads) {
                Text(status)
                    .font(FoundryTheme.caption.monospacedDigit())
                    .foregroundStyle(FoundryTheme.textTertiary)
                    .contentTransition(.numericText())
            }
            if state.mode == .emojiPicker, let emoji = state.emojiPicker.selectedEmoji {
                Text(emoji.name.capitalized)
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textTertiary)
                    .lineLimit(1)
            }
                        if state.mode == .clipboardHistory, state.clipboardHistory.items.isEmpty == false {
                Text(state.clipboardHistory.countLabel)
                    .font(FoundryTheme.caption.monospacedDigit())
                    .foregroundStyle(FoundryTheme.textTertiary)
            }
        }
    }
}

private struct SearchResultsSurface: View {
    var state: CommandPanelState
    let execute: (CommandResult) -> Void
    let onMoreLayouts: () -> Void

    private static let resultsContentID = "results.content"

    private var selectedAnswer: CommandResult? {
        guard let selectedResult = state.session.selectedResult,
              selectedResult.payload.isAnswer else { return nil }
        return selectedResult
    }

    private var displayedResults: [CommandResult] {
        state.session.searchListResults
    }

    private var answerAlternatives: [CommandResult] {
        guard let selectedAnswer else { return [] }
        return state.session.results.filter { result in
            result.payload.isCalculatorConversion && result.id != selectedAnswer.id
        }
    }

    private var shouldExpandMediaResult: Bool {
        displayedResults.count == 1 && displayedResults.first.map(isMediaDownload) == true
    }

    var body: some View {
        let answer = selectedAnswer
        let results = displayedResults
        let selectedID = state.session.selectedResultID
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if let answer {
                        AnswerCard(result: answer, alternatives: answerAlternatives) { result in
                            state.session.select(resultID: result.id)
                        }
                        .padding(.bottom, 18)

                        if let first = results.first, first.payload.usesTheQuery {
                            CalculatorUseWithHeader(query: state.session.query)
                                .padding(.bottom, 4)
                        }
                    }

                    if state.isHome && answer == nil {
                        if state.session.favoriteResults.isEmpty == false {
                            FavoritesRow(results: state.session.favoriteResults, showsShortcuts: state.session.isCommandHeld, onSelect: execute)
                                .padding(.bottom, 14)
                        }

                        let homeLayouts = CommandPanelView.layoutResults(from: results, for: [.leftHalf, .rightHalf, .maximize, .center])
                        if homeLayouts.count > 1 && homeLayouts.contains(where: { state.session.hasUsage(for: $0.id) }) {
                            WindowLayoutPicker(
                                results: homeLayouts,
                                onSelect: execute,
                                onMore: onMoreLayouts
                            )
                            .padding(.bottom, 14)
                        }

                        let sections = state.session.homeSections
                        if sections.suggestions.isEmpty == false {
                            HomeSectionHeader(title: "Recent")
                            ForEach(Array(sections.suggestions.prefix(5)), id: \.id) { result in
                                resultRow(result, selectedID: selectedID, showKind: true)
                            }
                        }

                        if sections.commands.isEmpty == false {
                            HomeSectionHeader(title: "Commands")
                                .padding(.top, sections.suggestions.isEmpty ? 0 : 12)
                            ForEach(Array(sections.commands.prefix(5)), id: \.id) { result in
                                resultRow(result, selectedID: selectedID, showKind: true)
                            }
                        }
                    } else {
                        ForEach(results, id: \.id) { result in
                            resultRow(result, selectedID: selectedID, showKind: true)
                        }
                    }
                }
                .padding(.horizontal, FoundryTheme.Panel.resultInset)
                .id(Self.resultsContentID)
            }
            .contentMargins(.vertical, answer == nil ? FoundryTheme.Panel.resultMargin : 12, for: .scrollContent)
            .scrollIndicators(.never)
            .background(Color.clear)
            .onChange(of: state.session.selectionScrollToken) { _, _ in
                guard let resultID = state.session.selectedResultID else { return }
                if state.session.navigableResults.first?.id == resultID {
                    proxy.scrollTo(Self.resultsContentID, anchor: .top)
                } else {
                    proxy.scrollTo(resultID)
                }
            }
        }
    }

    private func isMediaDownload(_ result: CommandResult) -> Bool {
        result.primaryAction.behavior is DownloadMediaAction
    }

    @ViewBuilder
    private func resultRow(_ result: CommandResult, selectedID: String?, showKind: Bool = false) -> some View {
        if isMediaDownload(result) {
            MediaResultRow(result: result, isSelected: selectedID == result.id, isExpanded: shouldExpandMediaResult)
                .id(result.id)
                .rowActivation(isSelected: selectedID == result.id) { execute(result) }
        } else {
            let preference = state.settings.commandPreferences[result.id]
            ResultRow(
                result: result,
                isSelected: selectedID == result.id,
                alias: preference?.aliases.first,
                hotkey: preference?.globalHotkey?.displayName,
                isRunning: HomeSuggestionRules.appBundleIdentifier(payload: result.payload).map(state.session.runningAppBundleIDs.contains) ?? false,
                kindLabel: showKind ? resultKindLabel(for: result) : nil
            )
                .id(result.id)
                .rowActivation(isSelected: selectedID == result.id) { execute(result) }
        }
    }

    private func resultKindLabel(for result: CommandResult) -> String {
        switch result.payload {
        case .quicklink: return "Quicklink"
        case .file: return "File"
        case .time: return "Time"
        case .date: return "Date"
        case .aiPrompt: return "AI"
        case let .value(label): return label
        default: break
        }
        switch result.route {
        case .calculator: return "Calculation"
        case .translation: return "Translation"
        case .mediaDownload: return "Download"
        case .notesSearch: return "Note"
        case .aiResponse: return "AI"
        case .macUtility: return "System"
        case .browserTab: return "Tab"
        case .browserBookmark: return "Bookmark"
        case .browserHistory: return "History"
        case .developerTool: return "Developer Tool"
        case nil: break
        }
        return switch ResultSection.of(result) {
        case .applications: "Application"
        case .files: "File"
        case .notes: "Note"
        case .snippets: "Snippet"
        case .browser: "Browser"
        case .commands, .fallback: "Command"
        }
    }
}
