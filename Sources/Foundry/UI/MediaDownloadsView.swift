import AppKit
import FoundryDomain
import SwiftUI
import UniformTypeIdentifiers

struct MediaDownloadsView: View {
    var manager: MediaDownloadManager
    let start: (String) -> Int
    let cancel: (UUID) -> Void
    let retry: (MediaDownloadItem) -> Void
    var performHaptic: () -> Void = {}
    var notify: (ActionFeedback) -> Void = { _ in }
    var siteIcons = true

    @State private var notice: MediaDownloadItem?
    @State private var noticeFiles: [URL] = []
    @State private var noticeDismissTask: Task<Void, Never>?
    @State private var isDropTargeted = false

    static func statusText(for manager: MediaDownloadManager) -> String? {
        let activeIDs = manager.activeIDs
        guard activeIDs.isEmpty == false else { return nil }
        var speed = 0.0
        for id in activeIDs {
            if let itemSpeed = manager.entry(for: id)?.item.progress.speedBytesPerSecond {
                speed += itemSpeed
            }
        }
        let count = String(localized: "\(activeIDs.count) downloading")
        guard speed > 0 else { return count }
        return count + " · " + ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .binary) + "/s"
    }

    static func returnLabel(for manager: MediaDownloadManager) -> LocalizedStringResource {
        guard manager.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let item = manager.selectedItem else {
            return "Download"
        }
        switch item.status {
        case .completed: return "Open"
        case .failed, .cancelled: return "Retry"
        case .active: return "Download"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let message = manager.composerMessage {
                InlineNotice(level: .warning, text: LocalizedStringResource(stringLiteral: message))
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            if manager.hasItems == false {
                emptyState
            } else {
                queue
            }
        }
        .overlay(alignment: .bottom) {
            if let notice {
                completionNotice(notice)
                    .padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: FoundryTheme.Radius.overlay, style: .continuous)
                    .strokeBorder(FoundryTheme.selectionBorder, lineWidth: 1)
                    .padding(FoundryTheme.Spacing.xs)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.url, .plainText], isTargeted: $isDropTargeted) { providers in
            receiveDroppedLinks(providers)
        }
        .onChange(of: manager.completionSequence) { _, _ in
            guard let id = manager.lastCompletedID,
                  let item = manager.item(for: id),
                  item.status == .completed else { return }
            showNotice(item)
        }
    }

    private func showNotice(_ item: MediaDownloadItem) {
        noticeDismissTask?.cancel()
        noticeFiles = item.progress.outputURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        notice = item
        performHaptic()
        noticeDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard Task.isCancelled == false else { return }
            withAnimation(FoundryTheme.Motion.overlayOut) {
                notice = nil
                noticeFiles = []
            }
        }
    }

    private func completionNotice(_ item: MediaDownloadItem) -> some View {
        HStack(spacing: 10) {
            if let path = item.progress.outputURLs.first?.path {
                FileIcon(path: path) { Color.clear }
                    .frame(width: 26, height: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.progress.title)
                    .font(FoundryTheme.body)
                    .foregroundStyle(FoundryTheme.textPrimary)
                    .lineLimit(1)
                Text("Download complete")
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textTertiary)
            }
            Spacer(minLength: 8)
            if noticeFiles.isEmpty == false {
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting(noticeFiles); notice = nil }
                    .buttonStyle(FoundryQuietButtonStyle())
                if noticeFiles.count == 1, let file = noticeFiles.first {
                    Button("Open") { NSWorkspace.shared.open(file); notice = nil }
                        .buttonStyle(FoundryQuietButtonStyle())
                }
            }
            Button { notice = nil } label: {
                Image(systemName: "xmark")
                    .font(FoundryTheme.Glyph.xs)
                    .foregroundStyle(FoundryTheme.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: FoundryTheme.Radius.overlay, style: .continuous)
                .fill(FoundryTheme.fillTint)
                .overlay(
                    RoundedRectangle(cornerRadius: FoundryTheme.Radius.overlay, style: .continuous)
                        .strokeBorder(FoundryTheme.separator, lineWidth: 1)
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Download complete: \(item.progress.title)")
        .accessibilityHint("Reveal or open the downloaded file")
    }

    private var queue: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let activeIDs = manager.activeIDs
                    let recentIDs = manager.recentIDs
                    if activeIDs.isEmpty == false {
                        sectionHeader(title: "Active", count: activeIDs.count, canClear: false)
                        let firstActive = activeIDs.last
                        let lastActive = activeIDs.first
                        ForEach(activeIDs.reversed(), id: \.self) { id in
                            if let entry = manager.entry(for: id) {
                                MediaDownloadRow(
                                    entry: entry,
                                    isSelected: manager.selectedID == id,
                                    siteIcons: siteIcons,
                                    isFirst: id == firstActive,
                                    isLast: id == lastActive,
                                    select: { manager.selectedID = manager.selectedID == id ? nil : id },
                                    cancel: cancel,
                                    retry: retry,
                                    redownload: { _ = start(entry.item.sourceURL) },
                                    notify: notify,
                                    remove: { manager.remove(id: id) }
                                )
                                .id(id)
                            }
                        }
                    }

                    if recentIDs.isEmpty == false {
                        sectionHeader(title: "Recent", count: recentIDs.count, canClear: true)
                            .padding(.top, activeIDs.isEmpty ? 0 : 18)
                        let firstRecent = recentIDs.last
                        let lastRecent = recentIDs.first
                        ForEach(recentIDs.reversed(), id: \.self) { id in
                            if let entry = manager.entry(for: id) {
                                MediaDownloadRow(
                                    entry: entry,
                                    isSelected: manager.selectedID == id,
                                    siteIcons: siteIcons,
                                    isFirst: id == firstRecent,
                                    isLast: id == lastRecent,
                                    select: { manager.selectedID = manager.selectedID == id ? nil : id },
                                    cancel: cancel,
                                    retry: retry,
                                    redownload: { _ = start(entry.item.sourceURL) },
                                    notify: notify,
                                    remove: { manager.remove(id: id) }
                                )
                                .id(id)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .onChange(of: manager.selectedID) { _, id in
                guard let id else { return }
                proxy.scrollTo(id)
            }
        }
    }

    private func sectionHeader(title: String, count: Int, canClear: Bool) -> some View {
        HStack {
            Text(title)
                .font(FoundryTheme.micro)
                .foregroundStyle(FoundryTheme.textQuaternary)

            Text("\(count)")
                .font(FoundryTheme.mono)
                .foregroundStyle(FoundryTheme.textQuaternary)

            Spacer()

            if canClear {
                Button("Clear List") { manager.clearFinished() }
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textTertiary)
                    .buttonStyle(FoundryQuietButtonStyle())
                    .help("Clear finished, failed and cancelled downloads from this list. The files stay on disk.")
            }
        }
        .padding(.horizontal, 2)
        .padding(.bottom, 8)
    }

    private var emptyState: some View {
        VStack(spacing: FoundryTheme.Spacing.sm) {
            FoundryEmptyState(
                symbol: "arrow.down",
                title: "Download a video or audio file",
                message: "Paste a YouTube, playlist, social video or direct media link above, then press Return.",
                actionTitle: "Open Download Folder",
                action: { NSWorkspace.shared.open(MediaDownloadDestination.folder) }
            )
            Menu {
                capabilityMenuItem(manager.capabilities.direct)
                capabilityMenuItem(manager.capabilities.cobalt)
                capabilityMenuItem(manager.capabilities.youtube)
            } label: {
                Label("Supported links", systemImage: "info.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(FoundryTheme.caption)
            .foregroundStyle(FoundryTheme.textTertiary)
        }
        .frame(maxHeight: .infinity)
    }

    nonisolated static func skippedMessage(remaining: String) -> String? {
        let count = remaining.split(whereSeparator: \.isWhitespace).count
        guard count > 0 else { return nil }
        return count == 1
            ? String(localized: "1 link isn’t supported and was left in the box.")
            : String(localized: "\(count) links aren’t supported and were left in the box.")
    }

    nonisolated static func faviconURL(for source: String, siteIcons: Bool) -> URL? {
        guard siteIcons, let host = URL(string: source)?.host, host.isEmpty == false else { return nil }
        return URL(string: "https://icons.duckduckgo.com/ip3/\(host).ico")
    }

    private func receiveDroppedLinks(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in appendDroppedLink(url.absoluteString) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                    guard let text = item as? String else { return }
                    Task { @MainActor in appendDroppedLink(text) }
                }
            }
        }
        return handled
    }

    private func appendDroppedLink(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return }
        manager.pasteText(trimmed)
    }

    @ViewBuilder
    private func capabilityMenuItem(_ capability: MediaDownloadCapability) -> some View {
        Text(capability.label)
        if case let .unavailable(_, reason) = capability {
            Text(reason)
        }
    }
}

private struct MediaDownloadRow: View {
    let entry: MediaDownloadEntry
    let isSelected: Bool
    let siteIcons: Bool
    let isFirst: Bool
    let isLast: Bool
    let select: () -> Void
    let cancel: (UUID) -> Void
    let retry: (MediaDownloadItem) -> Void
    let redownload: () -> Void
    let notify: (ActionFeedback) -> Void
    let remove: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fileError: String?
    @State private var isHovering = false

    private var item: MediaDownloadItem { entry.item }
    private var faviconURL: URL? { siteIcons ? item.faviconURL : nil }

    private var rowShape: UnevenRoundedRectangle {
        let top = isFirst ? FoundryTheme.Radius.overlay : 0
        let bottom = isLast ? FoundryTheme.Radius.overlay : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: top,
            bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom,
            topTrailingRadius: top,
            style: .continuous
        )
    }

    var body: some View {
        let item = entry.item
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                leadingIcon

                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(item.progress.title)
                            .font(FoundryTheme.body)
                            .foregroundStyle(FoundryTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(item.progress.title)

                        if let current = item.progress.currentItem, let total = item.progress.totalItems {
                            Text("\(current) of \(total)")
                                .font(FoundryTheme.mono)
                                .foregroundStyle(FoundryTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .frame(height: FoundryTheme.Control.glyph)
                                .background(FoundryTheme.fillTint)
                                .clipShape(Capsule())
                        }

                        Spacer(minLength: 4)

                        Text(statusLabel)
                            .font(FoundryTheme.micro)
                            .foregroundStyle(statusColor)
                            .contentTransition(.numericText())
                    }

                    if item.status == .active, let fraction = item.progress.fractionCompleted {
                        ZStack(alignment: .leading) {
                            Capsule().fill(FoundryTheme.fillTint)
                            Capsule()
                                .fill(FoundryTheme.accent)
                                .scaleEffect(x: max(fraction, 0.01), y: 1, anchor: .leading)
                                .animation(reduceMotion ? nil : FoundryTheme.Motion.progress, value: fraction)
                        }
                        .frame(height: FoundryTheme.Control.track)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Download progress")
                        .accessibilityValue("\(Int(fraction * 100)) percent")
                    }

                    HStack(spacing: 5) {
                        Text(fileError ?? item.detailText)
                            .font(FoundryTheme.caption)
                            .foregroundStyle(FoundryTheme.textTertiary)
                            .lineLimit(item.status == .failed ? 3 : 1)
                            .textSelection(.enabled)
                            .help(fileError ?? item.detailText)

                        Spacer(minLength: 6)

                        actionButton
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(RowBackground(isSelected: isSelected, isHovering: isHovering))
            .animation(reduceMotion ? nil : FoundryTheme.Motion.hover, value: isHovering)
            .onHover { isHovering = $0 }
            .onTapGesture(perform: select)
            .accessibilityHint(item.status == .active ? "" : "Command-Delete removes this row")
            .contextMenu { rowMenu }

            if isLast == false {
                Rectangle()
                    .fill(FoundryTheme.fillHover)
                    .frame(height: FoundryTheme.hairline)
                    .padding(.leading, 48)
            }
        }
        .background(FoundryTheme.fillHover)
        .clipShape(rowShape)
        .overlay(
            MediaSectionRowBorder(isFirst: isFirst, isLast: isLast, radius: FoundryTheme.Radius.overlay)
                .stroke(FoundryTheme.fillTint, lineWidth: 1)
        )
    }

    private var leadingIcon: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if item.status == .completed, let path = item.progress.outputURLs.first?.path {
                    FileIcon(path: path) { hostIcon }
                } else {
                    hostIcon
                }
            }
            .frame(width: 34, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
                    .strokeBorder(FoundryTheme.fillTint, lineWidth: 1)
            )

            if item.status != .active {
                statusBadge
            }
        }
    }

    private var hostIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
                .fill(statusColor.opacity(FoundryTheme.Alpha.subtle))

            if let faviconURL {
                RemoteIcon(url: faviconURL) { fallbackGlyph }
                    .padding(5)
            } else {
                fallbackGlyph
            }

            if item.status == .active, item.progress.fractionCompleted == nil {
                RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
                    .fill(FoundryTheme.shadow)
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .scaleEffect(0.8)
            }
        }
    }

    private var fallbackGlyph: some View {
        Image(systemName: "link")
            .font(FoundryTheme.Glyph.sm)
            .foregroundStyle(statusColor)
    }

    private var statusBadge: some View {
        Image(systemName: badgeSymbol)
            .font(FoundryTheme.Glyph.xs)
            .foregroundStyle(.white)
            .frame(width: 13, height: 13)
            .background(statusColor)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
            .offset(x: 3, y: 3)
            .accessibilityHidden(true)
    }

    private var badgeSymbol: String {
        switch item.status {
        case .active: "arrow.down"
        case .completed: "checkmark"
        case .failed: "exclamationmark"
        case .cancelled: "xmark"
        }
    }

    @ViewBuilder
    private var rowMenu: some View {
        if item.status == .completed, item.progress.outputURLs.isEmpty == false {
            Button("Reveal in Finder") {
                let files = item.progress.outputURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
                if files.isEmpty == false { NSWorkspace.shared.activateFileViewerSelecting(files) }
            }
            Button("Redownload") { redownload() }
        }
        if let url = item.sourcePageURL {
            Button("Open Source Page") { NSWorkspace.shared.open(url) }
            Button("Copy URL") {
                NSPasteboard.general.copy(item.sourceURL)
                notify(.success(String(localized: "Copied link")))
            }
        }
        if item.status == .failed || item.status == .cancelled {
            Divider()
            Button("Retry Download") { retry(item) }
        }
        if item.status != .active {
            Divider()
            Button("Remove from List") { remove() }
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        if item.status == .completed, item.progress.outputURLs.isEmpty == false {
            Button(item.progress.outputURLs.count == 1 ? "Open" : "Show in Finder") {
                let files = item.progress.outputURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
                guard files.isEmpty == false else {
                    fileError = String(localized: "The saved files have been moved or deleted.")
                    return
                }
                if files.count == 1, let file = files.first {
                    NSWorkspace.shared.open(file)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting(files)
                }
            }
            .buttonStyle(FoundryQuietButtonStyle())
            .foregroundStyle(FoundryTheme.textSecondary)
        } else if item.status == .active {
            Button("Cancel") { cancel(item.id) }
                .buttonStyle(FoundryQuietButtonStyle())
                .foregroundStyle(FoundryTheme.textSecondary)
                .help("Cancel download")
        } else if item.status == .failed || item.status == .cancelled {
            Button("Retry") { retry(item) }
                .buttonStyle(FoundryQuietButtonStyle())
                .foregroundStyle(FoundryTheme.textSecondary)
                .help("Retry download")
        }

        if item.status != .active {
            Button(action: remove) {
                Image(systemName: "xmark")
            }
            .buttonStyle(FoundryQuietButtonStyle())
            .foregroundStyle(FoundryTheme.textTertiary)
            .help("Remove from list")
            .accessibilityLabel("Remove \(item.progress.title) from history")
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .active: FoundryTheme.accent
        case .completed: FoundryTheme.success
        case .failed: FoundryTheme.destructive
        case .cancelled: FoundryTheme.warning
        }
    }

    private var statusLabel: String {
        switch item.status {
        case .active:
            if let fraction = item.progress.fractionCompleted { return "\(Int(fraction * 100))%" }
            switch item.progress.phase {
            case .preparing: return "Preparing"
            case .resolving: return "Resolving"
            default: return "Downloading"
            }
        case .completed: return "Complete"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }
}

private struct MediaSectionRowBorder: Shape {
    let isFirst: Bool
    let isLast: Bool
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        if isFirst && isLast {
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
        }
        var path = Path()
        let r = min(radius, min(rect.width, rect.height) / 2)
        if isFirst {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
            path.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
                        startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
                        startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        } else if isLast {
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r,
                        startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
            path.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r,
                        startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        } else {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        return path
    }
}
