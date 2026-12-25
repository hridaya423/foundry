import AppKit
import Foundation
import SwiftUI

struct QuickAIHeaderControlsView: View {
    @Bindable var quickAI: QuickAIState
    @FocusState.Binding var inputFocused: Bool
    let onNewChat: () -> Void
    @State private var isShowingThreads = false

    var body: some View {
        HStack(spacing: 8) {
            QuickAIComposer(
                text: $quickAI.quickAIQuery,
                placeholder: quickAI.activeThread?.messages.isEmpty == false ? "Ask follow-up…" : "Ask anything…",
                onSubmit: { Task { await quickAI.submit() } }
            )
            .focused($inputFocused)
            .frame(height: FoundryTheme.Control.row)

            if quickAI.isQuickAILoading {
                FoundryIconButton(systemName: "stop.circle.fill", accessibilityLabel: "Stop answering", tint: FoundryTheme.textSecondary) {
                    quickAI.stop()
                }
                .help("Stop (⌘.)")
            }

            Button {
                quickAI.loadIfNeeded()
                isShowingThreads = true
            } label: {
                 Image(systemName: "text.bubble")
                     .font(FoundryTheme.Glyph.sm)
                     .foregroundStyle(FoundryTheme.textSecondary)
                     .frame(width: 30, height: 30)
             }
             .buttonStyle(.plain)
             .help("Chats")
             .accessibilityLabel("Chats")
             .popover(isPresented: $isShowingThreads, arrowEdge: .bottom) {
                 QuickAIThreadPicker(quickAI: quickAI, onNewChat: {
                     isShowingThreads = false
                     onNewChat()
                 }, isPresented: $isShowingThreads)
             }
        }
    }
}

struct QuickAISurfaceView: View {
    @Bindable var quickAI: QuickAIState
    var aiSettings: AISettingsState
    var onOpenAISettings: () -> Void

    var body: some View {
        let streamingBlocks = shouldShowStreamingResponse ? AIMarkdownBlocks.split(quickAI.quickAIResponse) : []
        let lastStreamingBlock = streamingBlocks.count - 1
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: FoundryTheme.Spacing.xs) {
                    if let active = quickAI.activeThread, active.messages.isEmpty, quickAI.isQuickAILoading == false {
                        QuickAIEmptyState { prompt in
                            quickAI.quickAIQuery = prompt
                            Task { await quickAI.submit() }
                        }
                    } else if let active = quickAI.activeThread {
                        ForEach(active.messages) { message in
                            quickAIMessageRow(message)
                                .padding(.bottom, FoundryTheme.Spacing.xs)
                        }
                    }

                    if quickAI.isQuickAILoading,
                       quickAI.quickAIStatus.hasPrefix("Using ") == false,
                       quickAI.quickAIStatus.hasPrefix("Finished ") == false {
                        QuickAIActivityRow(status: quickAI.quickAIStatus)
                            .padding(.bottom, FoundryTheme.Spacing.xs)
                    }

                    if streamingBlocks.isEmpty == false {
                        ForEach(0..<streamingBlocks.count, id: \.self) { index in
                            AIMarkdownBlockView(
                                text: streamingBlocks[index],
                                shouldCache: quickAI.isQuickAILoading == false || index < lastStreamingBlock
                            )
                            .equatable()
                            .font(FoundryTheme.bodySecondary)
                            .foregroundStyle(FoundryTheme.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if let error = quickAI.quickAIError, quickAI.isQuickAILoading == false {
                        InlineNotice(level: .error, text: "\(error)")
                            .padding(.top, FoundryTheme.Spacing.xs)
                    }

                    if quickAI.quickAILastFailedPrompt != nil, quickAI.isQuickAILoading == false {
                        HStack(spacing: 10) {
                            FoundryActionButton(title: "Retry", systemName: "arrow.clockwise") {
                                quickAI.retry()
                            }
                            QuickAIModelMenu(quickAI: quickAI, aiSettings: aiSettings, title: "Switch Model", openAISettings: onOpenAISettings)
                            FoundryActionButton(title: "AI Settings…", systemName: "gear", action: onOpenAISettings)
                        }
                            .padding(.top, 2)
                    }

                    Color.clear.frame(height: FoundryTheme.hairline).id(Self.bottomID)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
            }
            .onAppear {
                quickAI.loadIfNeeded()
            }
            .onChange(of: streamingBlocks.count) {
                guard quickAI.isQuickAILoading else { return }
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
            .onChange(of: quickAI.activeThread?.messages.count) {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
    }

    private static let bottomID = "quickAI.bottom"

    private var shouldShowStreamingResponse: Bool {
        guard quickAI.quickAIResponse.isEmpty == false else { return false }
        return quickAI.isQuickAILoading || quickAI.quickAIThreads.first(where: { $0.id
            == quickAI.activeQuickAIThreadID })?.messages.last?.content != quickAI.quickAIResponse
    }

    @ViewBuilder
    private func quickAIMessageRow(_ message: AIChatMessage) -> some View {
        if message.role == .tool {
            let event = message.toolEvent ?? .init(name: message.content, result: "")
            QuickAIToolEventRow(name: event.name, isRunning: event.isRunning, result: event.result)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: message.role == .user ? "person.crop.circle" : "sparkles")
                    .font(FoundryTheme.Glyph.sm)
                    .foregroundStyle(FoundryTheme.textQuaternary)
                    .frame(width: 20)

                AIFormattedText(content: message.content)
                    .font(FoundryTheme.bodySecondary)
                    .foregroundStyle(message.role == .user ? FoundryTheme.textSecondary : FoundryTheme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if message.role == .assistant {
                    CopyMessageButton(content: message.content)
                }
            }
        }
    }
}

private struct QuickAIEmptyState: View {
    let ask: (String) -> Void

    private static let suggestions = [
        "Summarize what’s on my clipboard",
        "Explain a shell command",
        "Draft a short, friendly reply"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: FoundryTheme.Spacing.xs) {
            ForEach(Self.suggestions, id: \.self) { suggestion in
                Button { ask(suggestion) } label: {
                    Label(suggestion, systemImage: "sparkles")
                        .font(FoundryTheme.body)
                        .foregroundStyle(FoundryTheme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(FoundryTheme.fillHover, in: RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(.top, 8)
    }
}

private struct CopyMessageButton: View {
    let content: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.copy(content)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(FoundryTheme.Glyph.xs)
                .foregroundStyle(FoundryTheme.textQuaternary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied" : "Copy answer")
        .help("Copy answer")
    }
}

private struct QuickAIActivityRow: View {
    let status: String

    var body: some View {
        QuickAIActivityLabel(text: QuickAIToolPresentation.activity(for: status).label)
    }
}

private struct QuickAIToolEventRow: View {
    let name: String
    let isRunning: Bool
    let result: String?

    var body: some View {
        let presentation = QuickAIToolPresentation.tool(named: name, running: isRunning)
        VStack(alignment: .leading, spacing: 6) {
            if isRunning {
                QuickAIActivityLabel(text: presentation.label)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: presentation.icon)
                        .font(FoundryTheme.Glyph.sm)
                        .foregroundStyle(FoundryTheme.textQuaternary)
                        .frame(width: 20)
                    Text(presentation.label)
                        .font(FoundryTheme.body)
                        .foregroundStyle(FoundryTheme.textSecondary)
                    Image(systemName: "checkmark")
                        .font(FoundryTheme.Glyph.xs)
                        .foregroundStyle(FoundryTheme.textQuaternary)
                }
            }

            if let result, result.isEmpty == false {
                Text(result)
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textTertiary)
                    .lineLimit(4)
                    .padding(.leading, 30)
            }
        }
    }
}

private struct QuickAIActivityLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 20)
            Text(text)
                .font(FoundryTheme.body)
                .foregroundStyle(FoundryTheme.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private enum QuickAIToolPresentation {
    static func activity(for status: String) -> (icon: String, label: String) {
        tool(named: status.lowercased(), running: true)
    }

    static func tool(named name: String, running: Bool) -> (icon: String, label: String) {
        let normalized = name.replacingOccurrences(of: "_", with: " ").lowercased()
        if normalized.hasPrefix("web search:") {
            let query = name.split(separator: ":", maxSplits: 1).last.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "the web"
            let summary = String(query.prefix(72))
            let isSource = query.lowercased().hasPrefix("http://") || query.lowercased().hasPrefix("https://")
            if isSource { return ("link", running ? "Checking source" : "Source: \(summary)") }
            return ("link", running ? "Searching: \(summary)" : "Searched: \(summary)")
        }
        if normalized.contains("web search") { return ("link", running ? "Searching the web" : "Web search") }
        if normalized.contains("system context") { return ("clock", running ? "Checking system context" : "System context") }
        if normalized.contains("clipboard") { return ("doc.on.clipboard", running ? "Reading clipboard" : "Clipboard") }
        if normalized.contains("open url") { return ("safari", running ? "Opening website" : "Opened website") }
        if normalized.contains("open app") { return ("app", running ? "Opening application" : "Opened application") }
        if normalized.contains("copy text") { return ("doc.on.doc", running ? "Copying text" : "Copied text") }
        if normalized.contains("synthesizing") { return ("sparkles", "Synthesizing answer") }
        return ("sparkles", running ? "Thinking" : normalized.capitalized)
    }
}

enum AIMarkdownBlocks {
    static func split(_ content: String) -> [String] {
        guard content.isEmpty == false else { return [] }
        let utf8 = content.utf8
        var blocks: [String] = []
        var blockStart: String.UTF8View.Index?
        var blockEnd = utf8.startIndex
        var fenceChar: UInt8 = 0
        var fenceLength = 0
        var lineStart = utf8.startIndex

        while lineStart < utf8.endIndex {
            var lineEnd = lineStart
            while lineEnd < utf8.endIndex, utf8[lineEnd] != 0x0A {
                utf8.formIndex(after: &lineEnd)
            }
            var contentEnd = lineEnd
            if contentEnd > lineStart {
                let before = utf8.index(before: contentEnd)
                if utf8[before] == 0x0D { contentEnd = before }
            }
            let nextLineStart = lineEnd < utf8.endIndex ? utf8.index(after: lineEnd) : utf8.endIndex
            let lineSlice = utf8[lineStart..<contentEnd]

            if fenceLength > 0 {
                if blockStart == nil { blockStart = lineStart }
                blockEnd = contentEnd
                if isClosingFence(lineSlice, char: fenceChar, minLength: fenceLength) {
                    fenceChar = 0
                    fenceLength = 0
                }
            } else if isBlankLine(lineSlice) {
                if let start = blockStart {
                    blocks.append(String(content[start..<blockEnd]))
                    blockStart = nil
                }
            } else {
                if blockStart == nil { blockStart = lineStart }
                blockEnd = contentEnd
                if let opening = openingFence(lineSlice) {
                    fenceChar = opening.char
                    fenceLength = opening.length
                }
            }
            lineStart = nextLineStart
        }

        if let start = blockStart {
            blocks.append(String(content[start..<blockEnd]))
        }
        return blocks.isEmpty ? [content] : blocks
    }

    private static func isBlankLine(_ line: Substring.UTF8View) -> Bool {
        for byte in line where byte != 0x20 && byte != 0x09 && byte != 0x0D {
            return false
        }
        return true
    }

    private static func openingFence(_ line: Substring.UTF8View) -> (char: UInt8, length: Int)? {
        var index = line.startIndex
        var leadingSpaces = 0
        while index < line.endIndex, line[index] == 0x20, leadingSpaces < 3 {
            leadingSpaces += 1
            line.formIndex(after: &index)
        }
        guard index < line.endIndex else { return nil }
        let marker = line[index]
        guard marker == 0x60 || marker == 0x7E else { return nil }
        var count = 0
        while index < line.endIndex, line[index] == marker {
            count += 1
            line.formIndex(after: &index)
        }
        guard count >= 3 else { return nil }
        if marker == 0x60 {
            while index < line.endIndex {
                if line[index] == 0x60 { return nil }
                line.formIndex(after: &index)
            }
        }
        return (marker, count)
    }

    private static func isClosingFence(_ line: Substring.UTF8View, char: UInt8, minLength: Int) -> Bool {
        var index = line.startIndex
        var leadingSpaces = 0
        while index < line.endIndex, line[index] == 0x20, leadingSpaces < 3 {
            leadingSpaces += 1
            line.formIndex(after: &index)
        }
        var count = 0
        while index < line.endIndex, line[index] == char {
            count += 1
            line.formIndex(after: &index)
        }
        guard count >= minLength else { return false }
        while index < line.endIndex {
            let byte = line[index]
            guard byte == 0x20 || byte == 0x09 || byte == 0x0D else { return false }
            line.formIndex(after: &index)
        }
        return true
    }
}

struct AIFormattedText: View {
    let content: String
    var isStreaming: Bool = false

    final class ParsedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    static let parsedCache: NSCache<NSString, ParsedBox> = {
        let cache = NSCache<NSString, ParsedBox>()
        cache.countLimit = 256
        return cache
    }()

    static func releaseCachedMarkdown() {
        parsedCache.removeAllObjects()
    }

    var body: some View {
        let blocks = AIMarkdownBlocks.split(content)
        if blocks.count <= 1 {
            AIMarkdownBlockView(text: blocks.first ?? content, shouldCache: isStreaming == false)
                .equatable()
        } else {
            let lastIndex = blocks.count - 1
            LazyVStack(alignment: .leading, spacing: FoundryTheme.Spacing.xs) {
                ForEach(0..<blocks.count, id: \.self) { index in
                    AIMarkdownBlockView(
                        text: blocks[index],
                        shouldCache: isStreaming == false || index < lastIndex
                    )
                    .equatable()
                }
            }
        }
    }

    static func attributed(_ content: String, cache: Bool = true) -> AttributedString? {
        let key = content as NSString
        if cache, let cached = parsedCache.object(forKey: key) { return cached.value }
        guard let parsed = try? AttributedString(
            markdown: content,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return nil }
        if cache {
            parsedCache.setObject(ParsedBox(parsed), forKey: key)
        }
        return parsed
    }
}

private struct AIMarkdownBlockView: View, Equatable {
    let text: String
    let shouldCache: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.shouldCache == rhs.shouldCache
    }

    var body: some View {
        if let attributed = AIFormattedText.attributed(text, cache: shouldCache) {
            Text(attributed)
        } else {
            Text(text)
        }
    }
}

private struct QuickAIComposer: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> QuickAITextView {
        let view = QuickAITextView()
        view.placeholder = placeholder
        view.onSubmit = onSubmit
        view.delegate = context.coordinator
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view.textView)
        }
        return view
    }

    func updateNSView(_ nsView: QuickAITextView, context: Context) {
        if nsView.textView.string != text { nsView.textView.string = text }
        nsView.placeholder = placeholder
        nsView.onSubmit = onSubmit
        nsView.delegate = context.coordinator
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}

private final class QuickAITextView: NSScrollView {
    fileprivate var placeholder: String = "" { didSet { textView.needsDisplay = true } }
    fileprivate var onSubmit: (() -> Void)?
    fileprivate var textView: QuickAITextViewContent { textViewContent }
    fileprivate var delegate: NSTextViewDelegate? {
        get { textViewContent.delegate }
        set { textViewContent.delegate = newValue }
    }

    private let textViewContent = QuickAITextViewContent()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        verticalScroller?.controlSize = .small
        scrollerStyle = .overlay
        documentView = textViewContent
        textViewContent.isEditable = true
        textViewContent.isSelectable = true
        textViewContent.isRichText = false
        textViewContent.importsGraphics = false
        textViewContent.drawsBackground = false
        textViewContent.isVerticallyResizable = true
        textViewContent.isHorizontallyResizable = false
        textViewContent.textContainerInset = NSSize(width: 2, height: 8)
        textViewContent.textContainer?.widthTracksTextView = true
        textViewContent.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textViewContent.placeholderRef = { [weak self] in self?.placeholder ?? "" }
        textViewContent.submitAction = { [weak self] in self?.onSubmit?() }
        textViewContent.font = NSFont.systemFont(ofSize: 20, weight: .regular)
        textViewContent.textColor = .labelColor
        textViewContent.insertionPointColor = .controlAccentColor
        textViewContent.isAutomaticTextCompletionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class QuickAITextViewContent: NSTextView {
    var placeholderRef: (() -> String)?
    var submitAction: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 48:
            interpretKeyEvents([event])
        case 36:
            if event.modifierFlags.contains(.shift) {
                super.keyDown(with: event)
            } else {
                submitAction?()
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func insertTab(_ sender: Any?) {
        insertText("\t", replacementRange: selectedRange())
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let placeholder = placeholderRef?(), placeholder.isEmpty == false else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 20),
            .foregroundColor: NSColor.placeholderTextColor
        ]
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        placeholder.draw(at: NSPoint(x: x, y: textContainerInset.height), withAttributes: attrs)
    }
}

private struct QuickAIThreadPicker: View {
    @Bindable var quickAI: QuickAIState
    let onNewChat: () -> Void
    @Binding var isPresented: Bool
    @State private var filter = ""
    @State private var selectedID: UUID?

    private var threads: [AIChatThread] {
        let saved = quickAI.quickAIThreads.filter { $0.messages.isEmpty == false }
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard needle.isEmpty == false else { return saved }
        return saved.filter { $0.title.lowercased().contains(needle) }
    }

    private var selected: AIChatThread? {
        threads.first { $0.id == selectedID } ?? threads.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search chats…", text: $filter)
                .textFieldStyle(.roundedBorder)
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.return) {
                    guard let selected else { return .ignored }
                    open(selected)
                    return .handled
                }
                .onKeyPress(keys: [.delete]) { press in
                    guard press.modifiers.contains(.command), let selected else { return .ignored }
                    quickAI.deleteThread(id: selected.id)
                    return .handled
                }
            Button("New Chat") { onNewChat() }
                .keyboardShortcut("n")
            Divider()
            if threads.isEmpty {
                Text(filter.isEmpty ? "No chats yet" : "No matching chats")
                    .font(FoundryTheme.bodySecondary)
                    .foregroundStyle(FoundryTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(threads) { thread in
                                row(thread)
                                    .id(thread.id)
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: selectedID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .padding(10)
        .frame(width: 280, height: 320)
    }

    private func row(_ thread: AIChatThread) -> some View {
        HStack(spacing: 8) {
            Text(thread.title)
                .font(FoundryTheme.bodySecondary)
                .foregroundStyle(FoundryTheme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(RelativeDateTimeFormatter.abbreviated.localizedString(for: thread.updatedAt, relativeTo: .now))
                .font(FoundryTheme.caption.monospacedDigit())
                .foregroundStyle(FoundryTheme.textTertiary)
        }
        .padding(.horizontal, FoundryTheme.Spacing.xs)
        .frame(height: FoundryTheme.Control.compact)
        .background(RowBackground(isSelected: thread.id == selected?.id, isHovering: false, cornerRadius: FoundryTheme.Radius.control))
        .contentShape(Rectangle())
        .onTapGesture { open(thread) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(thread.id == selected?.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { open(thread) }
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard threads.isEmpty == false else { return .ignored }
        let index = threads.firstIndex { $0.id == selected?.id } ?? 0
        selectedID = threads[min(max(index + offset, 0), threads.count - 1)].id
        return .handled
    }

    private func open(_ thread: AIChatThread) {
        quickAI.selectThread(thread)
        isPresented = false
    }
}

struct QuickAIModelMenu: View {
    var quickAI: QuickAIState
    var aiSettings: AISettingsState
    var title: LocalizedStringResource?
    let openAISettings: () -> Void

    private var currentID: UUID? { quickAI.activeProfileID ?? aiSettings.defaultAIProfileID }

    func choose(_ id: UUID) { quickAI.useProfile(id) }

    var body: some View {
        Menu {
            ForEach(aiSettings.aiProfiles.filter(\.enabled)) { profile in
                Button { choose(profile.id) } label: {
                    if profile.id == currentID { Label(profile.name, systemImage: "checkmark") } else { Text(profile.name) }
                }
            }
            Divider()
            Button("AI Settings…", action: openAISettings)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(FoundryTheme.Glyph.xs)
                if let title {
                    Text(title)
                        .font(FoundryTheme.body)
                } else {
                    Text(aiSettings.aiProfiles.first { $0.id == currentID }?.name ?? String(localized: "Choose a model"))
                        .font(FoundryTheme.body)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(FoundryTheme.textSecondary)
            .padding(.horizontal, title == nil ? 0 : FoundryTheme.Spacing.md)
            .frame(height: FoundryTheme.Control.compact)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(FoundryQuietButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Model")
    }
}
