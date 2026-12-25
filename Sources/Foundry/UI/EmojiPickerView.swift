import AppKit
import SwiftUI

struct EmojiPickerView: View {
    var state: EmojiPickerState
    let copyAndDismiss: () -> Void

    private static let gap: CGFloat = 11.5
    private var columns: [GridItem] { Array(repeating: GridItem(.fixed(44), spacing: Self.gap), count: state.columns) }

    var body: some View {
        let results = state.resultCells
        if results.isEmpty {
            FoundryEmptyState(
                symbol: "face.smiling",
                title: "No emoji for “\(state.query)”",
                message: "Try a feeling or an object, like “happy” or “pizza”."
            )
        } else {
            let recents = state.recentCells
            let selectedID = state.selectedID
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if recents.isEmpty == false {
                            emojiSection(title: state.hasRecents ? "Recent" : "Suggested", cells: recents, selectedID: selectedID)
                        }
                        emojiSection(title: state.hasQuery ? "Results" : "All", cells: results, selectedID: selectedID)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .scrollIndicators(.never)
                .onChange(of: state.selectedID) { _, selectedID in
                    guard let selectedID else { return }
                    proxy.scrollTo(selectedID)
                }
            }
        }
    }

    @ViewBuilder
    private func emojiSection(title: String, cells: [EmojiPickerState.Cell], selectedID: String?) -> some View {
        Section {
            LazyVGrid(columns: columns, alignment: .leading, spacing: Self.gap) {
                ForEach(cells) { cell in
                    Button {
                        state.select(id: cell.id)
                        copyAndDismiss()
                    } label: {
                        EmojiCell(value: state.toneAppliedValue(cell.item), name: cell.item.name, isSelected: selectedID == cell.id)
                            .equatable()
                    }
                    .buttonStyle(.plain)
                    .id(cell.id)
                }
            }
        } header: {
            FoundrySectionHeader(title: title)
                .padding(.bottom, 12)
        }
    }
}

private struct EmojiCell: View, Equatable {
    let value: String
    let name: String
    let isSelected: Bool

    @State private var isHovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.value == rhs.value && lhs.name == rhs.name && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Text(value)
            .font(FoundryTheme.Glyph.lg)
            .frame(width: 44, height: 44)
            .background(RowBackground(isSelected: isSelected, isHovering: isHovering))
            .onHover { isHovering = $0 }
            .accessibilityLabel(name)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct EmojiSkinToneMenu: View {
    var state: EmojiPickerState

    var body: some View {
        Menu {
            ForEach(Array(EmojiPickerState.skinTones.enumerated()), id: \.offset) { index, tone in
                Button("✋\(tone)  ⌘\(index + 1)") { state.setSkinTone(tone) }
            }
        } label: {
            Text("✋\(state.skinTone)")
                .font(FoundryTheme.Glyph.md)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Skin tone (⌘1–6)")
        .accessibilityLabel("Skin tone")
    }
}
