import AppKit
@preconcurrency import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct FileShelfView: View {
    var state: FileShelfState
    let convertSelected: ([ShelfFile]) -> Void
    var extractText: (URL) -> Void = { _ in }
    var decodeBarcode: (URL) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if state.files.isEmpty {
                FoundryEmptyState(
                    symbol: "tray.and.arrow.down",
                    title: "File Shelf is empty",
                    message: "Drop files anywhere on Foundry. They stay here temporarily until you remove them or quit."
                )
            } else {
                HStack(alignment: .center, spacing: 8) {
                    FoundrySectionHeader(title: Self.headerTitle(selected: state.selectedIDs.isEmpty ? 0 : state.selectedFiles.count,
                        total: state.files.count))

                    if state.isRemovingBackground {
                        FoundryActionButton(
                            title: "Cancel",
                            systemName: "xmark",
                            action: state.cancelBackgroundRemoval
                        )
                    } else if state.isSettingUpBEN2 {
                        FoundryActionButton(title: String(localized: "Cancel Download"), systemName: "xmark", action: state.cancelBEN2Setup)
                    } else {
                        if state.selectedFiles.isEmpty == false {
                            FoundryActionButton(
                                title: "Convert",
                                systemName: "arrow.left.arrow.right",
                                action: { convertSelected(state.selectedFiles) }
                            )
                        }

                        if state.canRemoveBackgroundFromSelected || state.canTryExperimentalBackgroundRemovalFromSelected {
                            backgroundRemovalMenu
                        }
                    }
                }
                .padding(.horizontal, 4)

                if state.backgroundRemovalStatus.isEmpty == false {
                    FoundryStatusBanner(
                        text: state.backgroundRemovalStatus,
                        symbol: state.backgroundRemovalError == nil ? "checkmark.circle" : "exclamationmark.triangle",
                        tint: state.backgroundRemovalError
                            == nil ? (state.isRemovingBackground ? FoundryTheme.accent : FoundryTheme.success) : FoundryTheme.warning,
                        isLoading: state.isRemovingBackground
                    )
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(state.files) { file in
                                FileShelfRow(
                                    file: file,
                                    isSelected: state.selectedIDs.contains(file.id),
                                    canRemoveBackground: state.isRemovingBackground == false && state.supportsBackgroundRemoval(for: file),
                                    canTryBEN2: state.isRemovingBackground == false && state.canTryExperimentalBackgroundRemoval(for: file),
                                    needsModelDownload: state.isDetailedModelReady == false,
                                    isRemovingBackground: state.backgroundRemovalFileID == file.id && state.isRemovingBackground,
                                    reveal: { NSWorkspace.shared.activateFileViewerSelecting([file.url]) },
                                    removeBackground: {
                                        state.select(id: file.id)
                                        state.removeBackgroundFromSelected()
                                    },
                                    tryBEN2: {
                                        state.select(id: file.id)
                                        state.removeBackgroundDetailed()
                                    },
                                    cancelBackgroundRemoval: { state.cancelBackgroundRemoval() },
                                    extractText: { extractText(file.url) },
                                    decodeBarcode: { decodeBarcode(file.url) },
                                    remove: { state.remove(id: file.id) }
                                )
                                .id(file.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    let modifiers = NSEvent.modifierFlags
                                    if modifiers.contains(.shift) {
                                        state.extendSelection(to: file.id)
                                    } else if modifiers.contains(.command) {
                                        state.toggleSelection(id: file.id)
                                    } else {
                                        state.select(id: file.id)
                                    }
                                }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { state.toggleSelection(id: file.id) }
                                .onDrag { NSItemProvider(object: file.url as NSURL) }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: state.selectedID, initial: true) { _, id in
                        guard let id else { return }
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 14)
        .alert("Couldn't Remove Background", isPresented: backgroundRemovalErrorBinding) {
            if state.backgroundRemovalNeedsDestination {
                Button("Choose Save Location") { state.chooseBackgroundRemovalDestination() }
            }
            Button("Dismiss", role: .cancel) { state.dismissBackgroundRemovalError() }
        } message: {
            Text(state.backgroundRemovalError ?? String(localized: "This image couldn’t be read. Try a PNG or JPEG."))
        }
    }

    private var backgroundRemovalErrorBinding: Binding<Bool> {
        Binding(
            get: { state.backgroundRemovalError != nil },
            set: { isPresented in
                if isPresented == false { state.dismissBackgroundRemovalError() }
            }
        )
    }

    private var backgroundRemovalMenu: some View {
        Menu {
            if state.canRemoveBackgroundFromSelected {
                Button("Remove Background", action: state.removeBackgroundFromSelected)
            }
            if state.canTryExperimentalBackgroundRemovalFromSelected {
                FileShelfDetailedRemovalItem(needsDownload: state.isDetailedModelReady == false, action: state.removeBackgroundDetailed)
            }
        } label: {
            HStack(spacing: FoundryTheme.Spacing.xs) {
                Image(systemName: "wand.and.stars")
                    .font(FoundryTheme.Glyph.xs)
                Text("Remove Background")
                    .font(FoundryTheme.body)
                Image(systemName: "chevron.down")
                    .font(FoundryTheme.Glyph.xs)
            }
            .foregroundStyle(FoundryTheme.accent)
            .padding(.horizontal, FoundryTheme.Spacing.md)
            .frame(height: FoundryTheme.Control.compact)
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(FoundryQuietButtonStyle())
        .accessibilityLabel("Remove Background")
        .help("Remove the background from the selected images")
    }

    static func headerTitle(selected: Int, total: Int) -> String {
        guard selected > 0 else { return total == 1 ? String(localized: "1 File") : String(localized: "\(total) Files") }
        return String(localized: "\(selected) of \(total) Selected")
    }
}

struct FileShelfDetailedRemovalItem: View {
    let needsDownload: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Remove Background (Detailed)")
            if needsDownload { Text("One-time model download") }
        }
    }
}

struct FileShelfRow: View {
    let file: ShelfFile
    let isSelected: Bool
    let canRemoveBackground: Bool
    let canTryBEN2: Bool
    let needsModelDownload: Bool
    let isRemovingBackground: Bool
    let reveal: () -> Void
    let removeBackground: () -> Void
    let tryBEN2: () -> Void
    let cancelBackgroundRemoval: () -> Void
    let extractText: () -> Void
    let decodeBarcode: () -> Void
    let remove: () -> Void

    private var isImageFile: Bool {
        UTType(filenameExtension: file.url.pathExtension)?.conforms(to: .image) == true
    }

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            ShelfFileIcon(file: file)

            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .truncationMode(.middle)
                    .font(FoundryTheme.body)
                    .foregroundStyle(FoundryTheme.textPrimary)
                    .lineLimit(1)
                Text(file.location)
                    .font(FoundryTheme.rowDetail)
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if isSelected || isHovering {
                FoundryIconButton(
                    systemName: "folder",
                    accessibilityLabel: "Reveal \(file.name) in Finder",
                    action: reveal
                )

                FoundryIconButton(
                    systemName: "xmark",
                    accessibilityLabel: "Remove \(file.name) from File Shelf",
                    action: remove
                )
            }
        }
        .padding(.horizontal, FoundryTheme.Spacing.sm)
        .frame(height: FoundryTheme.Control.rowTall)
        .background(RowBackground(isSelected: isSelected, isHovering: isHovering))
        .animation(reduceMotion ? nil : FoundryTheme.Motion.hover, value: isHovering)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityHint("Select file")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .contextMenu {
            if isRemovingBackground {
                Button("Cancel Background Removal", action: cancelBackgroundRemoval)
            } else {
                if canRemoveBackground {
                    Button("Remove Background", action: removeBackground)
                }
                if canTryBEN2 {
                    FileShelfDetailedRemovalItem(needsDownload: needsModelDownload, action: tryBEN2)
                }
            }
            if isImageFile {
                Button("Extract Text (OCR)", action: extractText)
                Button("Read QR or Barcode", action: decodeBarcode)
            }
            Button("Reveal in Finder", action: reveal)
            Divider()
            Button("Remove from File Shelf", action: remove)
        }
    }
}

struct HomeFileShelf: View {
    let shelf: FileShelfState
    let open: (ShelfFile?) -> Void

    var body: some View {
        let files = shelf.homeFiles
        HStack(spacing: FoundryTheme.Strip.gap) {
            ForEach(files) { file in
                Button {
                    open(file)
                } label: {
                    HStack(spacing: FoundryTheme.Spacing.sm) {
                        ShelfFileIcon(file: file)
                            .frame(width: FoundryTheme.Strip.symbolSize)
                        Text(file.name)
                            .font(FoundryTheme.body)
                            .lineLimit(1)
                            .minimumScaleFactor(0.94)
                            .truncationMode(.middle)
                    }
                    .padding(.leading, FoundryTheme.Strip.inset)
                    .padding(.trailing, 4)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .frame(height: FoundryTheme.Control.row)
                    .contentShape(Rectangle())
                }
                .help(file.url.path)
                .onDrag { NSItemProvider(object: file.url as NSURL) }
                .contextMenu {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                    Button("Remove from File Shelf") { shelf.remove(id: file.id) }
                }
                .overlay(alignment: .trailing) {
                    Divider().frame(height: FoundryTheme.Control.line).offset(x: FoundryTheme.Strip.gap / 2)
                }
            }

            if shelf.isRemovingBackground {
                Text(shelf.compactSummary)
                    .font(FoundryTheme.Strip.detail)
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .lineLimit(1)
            }

            Button {
                open(nil)
            } label: {
                HStack(spacing: FoundryTheme.Spacing.xs) {
                    Image(systemName: "tray.full")
                        .font(FoundryTheme.Glyph.sm)
                    Text("File Shelf")
                        .font(FoundryTheme.body)
                        .lineLimit(1)
                    if shelf.files.count > 1 {
                        Text(shelf.files.count, format: .number)
                            .font(FoundryTheme.micro.monospacedDigit())
                            .padding(.horizontal, 6)
                            .frame(height: FoundryTheme.Control.glyph)
                            .background(FoundryTheme.fillSelected, in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(FoundryTheme.glyph(10))
                        .foregroundStyle(FoundryTheme.textSecondary)
                }
                .padding(.horizontal, FoundryTheme.Strip.inset)
                .frame(maxWidth: files.count == 3 && !shelf.isRemovingBackground ? .infinity : nil)
                .frame(height: FoundryTheme.Control.row)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("File Shelf")
            .accessibilityValue(shelf.compactSummary)
            .help("Open File Shelf")
        }
        .foregroundStyle(FoundryTheme.textPrimary)
        .buttonStyle(FoundryQuietButtonStyle(highlightsOnHover: true))
        .frame(height: FoundryTheme.Strip.shelfHeight)
        .background(WidgetSurface())
    }
}

private struct ShelfFileIcon: View {
    let file: ShelfFile
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: NSImage?

    var body: some View {
        let side = FoundryTheme.Control.compact
        Group {
            if let thumbnail {
                ShelfThumbnail(image: thumbnail)
            } else {
                FileIcon(path: file.url.path) { Image(systemName: "doc").font(FoundryTheme.Glyph.md) }
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
        .task(id: file.id) {
            guard UTType(filenameExtension: file.url.pathExtension)?.conforms(to: .image) == true else { return }
            let size = CGSize(width: side, height: side)
            let request = QLThumbnailGenerator.Request(fileAt: file.url, size: size, scale: scale, representationTypes: .thumbnail)
            let preview = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            guard !Task.isCancelled else { return }
            thumbnail = preview?.nsImage
        }
    }
}

struct ShelfThumbnail: View {
    let image: NSImage

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .frame(width: FoundryTheme.Control.compact, height: FoundryTheme.Control.compact)
            .background(FoundryTheme.fillTint)
            .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.badge, style: .continuous))
    }
}
