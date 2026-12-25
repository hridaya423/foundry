import SwiftUI
import FoundryDomain

struct WindowLayoutPicker: View {
    let results: [CommandResult]
    let onSelect: (CommandResult) -> Void
    let onMore: () -> Void

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: max(results.count, 1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Window layouts")
                    .font(FoundryTheme.body)
                    .foregroundStyle(FoundryTheme.textPrimary.opacity(FoundryTheme.Alpha.strong))

                Spacer()

                Button(action: onMore) {
                    HStack(spacing: 4) {
                        Text("View all")
                        Image(systemName: "chevron.right")
                            .font(FoundryTheme.Glyph.xs)
                    }
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .frame(minHeight: FoundryTheme.Control.mini)
                    .padding(.horizontal, 4)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show all window layouts")
            }
            .padding(.horizontal, 2)

            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(results, id: \.id) { result in
                    CompactLayoutButton(result: result) {
                        onSelect(result)
                    }
                }
            }
        }
        .padding(.horizontal, 2)
    }
}

private struct CompactLayoutButton: View {
    let result: CommandResult
    let action: () -> Void

    @State private var isHovering = false

    private var placement: FoundryDomain.WindowPlacement? {
        result.windowPlacement
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                LayoutDiagram(placement: placement, isSelected: false)
                    .frame(width: 34, height: 24)

                Text(placement?.shortTitle ?? result.title)
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: FoundryTheme.Control.row)
            .background(isHovering ? FoundryTheme.fillTint : FoundryTheme.fillSubtle)
            .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
                    .strokeBorder(isHovering ? FoundryTheme.selectionBorder : FoundryTheme.fillTint, lineWidth: 0.5)
            }
        }
        .buttonStyle(PressableButtonStyle())
        .onHover { isHovering = $0 }
        .help(result.title)
        .accessibilityLabel(result.title)
    }
}

struct WindowLayoutManager: View {
    let results: [CommandResult]
    let selectedResultID: String?
    let isLoading: Bool
    let onSelect: (CommandResult) -> Void
    let onHover: (CommandResult) -> Void

    @State private var family: SpatialLayoutFamily = .halves

    private var resultByPlacement: [FoundryDomain.WindowPlacement: CommandResult] {
        Dictionary(uniqueKeysWithValues: results.compactMap { result in
            result.windowPlacement.map { ($0, result) }
        })
    }

    private var selectedPlacement: FoundryDomain.WindowPlacement? {
        results.first { $0.id == selectedResultID }?.windowPlacement
    }

    var body: some View {
        let byPlacement = resultByPlacement
        let selected = selectedPlacement
        return VStack(spacing: 0) {
            managerHeader

            if results.isEmpty {
                emptyState
            } else {
                HStack(spacing: 0) {
                    spatialWorkspace(byPlacement: byPlacement)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Rectangle()
                        .fill(FoundryTheme.fillTint)
                        .frame(width: 1)
                        .padding(.vertical, 14)

                    utilityRail(byPlacement: byPlacement, selected: selected)
                        .frame(width: 218)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .onAppear { ensureVisibleSelection() }
        .onChange(of: results.count) { _, _ in
            ensureVisibleSelection()
        }
        .onChange(of: selectedResultID) { _, _ in
            revealFamily(for: selectedPlacement)
        }
    }

    private var managerHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.split.2x1")
                .font(FoundryTheme.Glyph.sm)
                .foregroundStyle(FoundryTheme.accent)
                .frame(width: 28, height: 28)
                .background(FoundryTheme.accentSubtle)
                .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text("Window layouts")
                    .font(FoundryTheme.body)
                    .foregroundStyle(FoundryTheme.textPrimary)

                Text("Arrange the frontmost window")
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textTertiary)
            }

            Spacer()
        }
        .padding(.horizontal, 18)
        .frame(height: FoundryTheme.Control.rowDouble)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(FoundryTheme.fillTint)
                .frame(height: FoundryTheme.hairline)
        }
    }

    private func spatialWorkspace(byPlacement: [FoundryDomain.WindowPlacement: CommandResult]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                ForEach(SpatialLayoutFamily.allCases, id: \.self) { option in
                    FamilyTab(title: option.title, isSelected: family == option) {
                        selectFamily(option)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(height: FoundryTheme.Control.compact)

            SpatialLayoutGrid(
                results: family.placements.compactMap { byPlacement[$0] },
                selectedResultID: selectedResultID,
                onSelect: onSelect,
                onHover: onHover
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, 12)
        .padding(.trailing, 14)
    }

    private func utilityRail(
        byPlacement: [FoundryDomain.WindowPlacement: CommandResult],
        selected: FoundryDomain.WindowPlacement?
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            UtilitySection(title: "Window") {
                VStack(spacing: 3) {
                    UtilityActionButton(
                        result: byPlacement[.maximize],
                        title: "Maximize",
                        systemName: "arrow.up.left.and.arrow.down.right",
                        isSelected: selected == .maximize,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                    UtilityActionButton(
                        result: byPlacement[.center],
                        title: "Center",
                        systemName: "rectangle.center.inset.filled",
                        isSelected: selected == .center,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                    UtilityActionButton(
                        result: byPlacement[.restore],
                        title: "Restore previous frame",
                        systemName: "arrow.uturn.backward",
                        isSelected: selected == .restore,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                }
            }

            UtilitySection(title: "Resize") {
                HStack(spacing: 5) {
                    UtilityIconButton(
                        result: byPlacement[.decreaseSize],
                        systemName: "minus",
                        label: "Shrink window",
                        isSelected: selected == .decreaseSize,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                    UtilityIconButton(
                        result: byPlacement[.increaseSize],
                        systemName: "plus",
                        label: "Grow window",
                        isSelected: selected == .increaseSize,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                }
            }

            UtilitySection(title: "Nudge") {
                HStack(spacing: 5) {
                    utilityIcon(.nudgeLeft, "arrow.left", "Nudge left", byPlacement: byPlacement, selected: selected)
                    utilityIcon(.nudgeUp, "arrow.up", "Nudge up", byPlacement: byPlacement, selected: selected)
                    utilityIcon(.nudgeDown, "arrow.down", "Nudge down", byPlacement: byPlacement, selected: selected)
                    utilityIcon(.nudgeRight, "arrow.right", "Nudge right", byPlacement: byPlacement, selected: selected)
                }
            }

            UtilitySection(title: "Display") {
                HStack(spacing: 5) {
                    UtilityIconButton(
                        result: byPlacement[.previousDisplay],
                        systemName: "chevron.left",
                        label: "Previous display",
                        isSelected: selected == .previousDisplay,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                    UtilityIconButton(
                        result: byPlacement[.nextDisplay],
                        systemName: "chevron.right",
                        label: "Next display",
                        isSelected: selected == .nextDisplay,
                        onSelect: onSelect,
                        onHover: onHover
                    )
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, 14)
        .padding(.top, 13)
    }

    private func utilityIcon(
        _ placement: FoundryDomain.WindowPlacement,
        _ systemName: String,
        _ label: String,
        byPlacement: [FoundryDomain.WindowPlacement: CommandResult],
        selected: FoundryDomain.WindowPlacement?
    ) -> some View {
        UtilityIconButton(
            result: byPlacement[placement],
            systemName: systemName,
            label: label,
            isSelected: selected == placement,
            onSelect: onSelect,
            onHover: onHover
        )
    }

    private var emptyState: some View {
        VStack(spacing: 9) {
            Spacer()
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(FoundryTheme.textSecondary)
                Text("Loading layouts…")
                    .font(FoundryTheme.bodySecondary)
                    .foregroundStyle(FoundryTheme.textSecondary)
            } else {
                Image(systemName: "rectangle.split.2x1")
                    .font(FoundryTheme.Glyph.lg)
                    .foregroundStyle(FoundryTheme.textTertiary)
                Text("No window layouts available")
                    .font(FoundryTheme.body)
                    .foregroundStyle(FoundryTheme.textSecondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func ensureVisibleSelection() {
        if selectedPlacement != nil {
            revealFamily(for: selectedPlacement)
        } else if let firstResult = resultByPlacement[.leftHalf] ?? results.first {
            onHover(firstResult)
        }
    }

    private func selectFamily(_ option: SpatialLayoutFamily) {
        family = option
        if let firstResult = option.placements.compactMap({ resultByPlacement[$0] }).first {
            onHover(firstResult)
        }
    }

    private func revealFamily(for placement: FoundryDomain.WindowPlacement?) {
        guard let placement, let matching = SpatialLayoutFamily.allCases.first(where: { $0.placements.contains(placement) }) else { return }
        family = matching
    }
}

private enum SpatialLayoutFamily: String, CaseIterable, Hashable {
    case halves
    case quarters
    case thirds
    case fourths

    var title: String {
        switch self {
        case .halves: return "Halves"
        case .quarters: return "Quarters"
        case .thirds: return "Thirds"
        case .fourths: return "Fourths"
        }
    }

    var placements: [FoundryDomain.WindowPlacement] {
        switch self {
        case .halves: return [.leftHalf, .rightHalf, .topHalf, .bottomHalf]
        case .quarters: return [.topLeft, .topRight, .bottomLeft, .bottomRight]
        case .thirds: return [.leftThird, .centerThird, .rightThird, .leftTwoThirds, .centerTwoThirds, .rightTwoThirds]
        case .fourths: return [.firstFourth, .secondFourth, .thirdFourth, .lastFourth, .firstThreeFourths, .lastThreeFourths]
        }
    }
}

private struct FamilyTab: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(isSelected ? FoundryTheme.micro : FoundryTheme.caption)
                .foregroundStyle(isSelected ? FoundryTheme.textPrimary : FoundryTheme.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: FoundryTheme.Control.mini)
                .background(isSelected ? FoundryTheme.fillSelected : (isHovering ? FoundryTheme.fillHover : Color.clear))
                .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SpatialLayoutGrid: View {
    let results: [CommandResult]
    let selectedResultID: String?
    let onSelect: (CommandResult) -> Void
    let onHover: (CommandResult) -> Void

    var body: some View {
        SpatialGridLayout(columns: 2, spacing: 7, minRowHeight: FoundryTheme.Control.editor) {
            ForEach(0..<results.count, id: \.self) { index in
                let result = results[index]
                SpatialLayoutButton(
                    result: result,
                    isSelected: selectedResultID == result.id,
                    onSelect: { onSelect(result) },
                    onHover: { onHover(result) }
                )
            }
        }
    }
}

private struct SpatialGridLayout: Layout {
    let columns: Int
    let spacing: CGFloat
    let minRowHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        let rows = max((subviews.count + columns - 1) / columns, 1)
        let rowHeight: CGFloat
        if let proposedHeight = proposal.height, proposedHeight.isFinite {
            rowHeight = max((proposedHeight - spacing * CGFloat(rows - 1)) / CGFloat(rows), minRowHeight)
        } else {
            rowHeight = minRowHeight
        }
        return CGSize(width: width, height: rowHeight * CGFloat(rows) + spacing * CGFloat(rows - 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.isEmpty == false else { return }
        let rows = max((subviews.count + columns - 1) / columns, 1)
        let colWidth = max((bounds.width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 0)
        let rowHeight = max((bounds.height - spacing * CGFloat(rows - 1)) / CGFloat(rows), minRowHeight)
        let tileProposal = ProposedViewSize(width: colWidth, height: rowHeight)
        for (index, subview) in subviews.enumerated() {
            let row = index / columns
            let col = index % columns
            let x = bounds.minX + CGFloat(col) * (colWidth + spacing)
            let y = bounds.minY + CGFloat(row) * (rowHeight + spacing)
            subview.place(at: CGPoint(x: x, y: y), proposal: tileProposal)
        }
    }
}

private struct SpatialLayoutButton: View {
    let result: CommandResult
    let isSelected: Bool
    let onSelect: () -> Void
    let onHover: () -> Void

    @State private var isHovering = false
    @Environment(\.foundryHoverHighlightsArmed) private var hoverHighlightsArmed

    private var placement: FoundryDomain.WindowPlacement? {
        result.windowPlacement
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 7) {
                LayoutDiagram(placement: placement, isSelected: isSelected)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                titleRow
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(tileBackground)
            .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.row, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: FoundryTheme.Radius.row, style: .continuous)
                    .strokeBorder(tileBorder, lineWidth: isSelected ? 1 : 0.5)
            }
        }
        .buttonStyle(PressableButtonStyle())
        .onHover { hovering in
            isHovering = hovering
            if hovering && hoverHighlightsArmed { onHover() }
        }
        .help(result.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(result.title)
        .accessibilityHint(result.subtitle ?? "Arrange the frontmost window")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var titleRow: some View {
        HStack(spacing: 6) {
            Text(placement?.shortTitle ?? result.title)
                .font(FoundryTheme.micro)
                .foregroundStyle(FoundryTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 0)

            if isSelected {
                Text("↵")
                    .font(FoundryTheme.micro)
                    .foregroundStyle(FoundryTheme.accent)
            }
        }
    }

    private var tileBackground: Color {
        if isSelected { return FoundryTheme.accentTintFill }
        if isHovering && hoverHighlightsArmed { return FoundryTheme.fillHover }
        return FoundryTheme.fillSubtle
    }

    private var tileBorder: Color {
        if isSelected { return FoundryTheme.accentStrong }
        if isHovering && hoverHighlightsArmed { return FoundryTheme.stroke }
        return FoundryTheme.fillTint
    }
}

private struct UtilitySection<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(FoundryTheme.micro)
                .foregroundStyle(FoundryTheme.textQuaternary)
            content
        }
    }
}

private struct UtilityActionButton: View {
    let result: CommandResult?
    let title: String
    let systemName: String
    let isSelected: Bool
    let onSelect: (CommandResult) -> Void
    let onHover: (CommandResult) -> Void

    @State private var isHovering = false
    @Environment(\.foundryHoverHighlightsArmed) private var hoverHighlightsArmed

    var body: some View {
        Button {
            if let result { onSelect(result) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: systemName)
                    .font(FoundryTheme.Glyph.xs)
                    .foregroundStyle(isSelected ? FoundryTheme.accent : FoundryTheme.textSecondary)
                    .frame(width: 16)

                Text(title)
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 0)

                if isSelected {
                    Text("↵")
                        .font(FoundryTheme.micro)
                        .foregroundStyle(FoundryTheme.accent)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: FoundryTheme.Control.compact)
            .background(controlBackground)
            .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(result == nil)
        .onHover { hovering in
            isHovering = hovering
            if hovering, hoverHighlightsArmed, let result { onHover(result) }
        }
        .accessibilityLabel(title)
    }

    private var controlBackground: Color {
        if isSelected { return FoundryTheme.accentSubtle }
        if isHovering && hoverHighlightsArmed { return FoundryTheme.fillHover }
        return Color.clear
    }
}

private struct UtilityIconButton: View {
    let result: CommandResult?
    let systemName: String
    let label: String
    let isSelected: Bool
    let onSelect: (CommandResult) -> Void
    let onHover: (CommandResult) -> Void

    @State private var isHovering = false
    @Environment(\.foundryHoverHighlightsArmed) private var hoverHighlightsArmed

    var body: some View {
        Button {
            if let result { onSelect(result) }
        } label: {
            Image(systemName: systemName)
                .font(FoundryTheme.Glyph.xs)
                .foregroundStyle(isSelected ? FoundryTheme.accent : FoundryTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: FoundryTheme.Control.compact)
                .background(controlBackground)
                .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
                        .strokeBorder(isHovering ? FoundryTheme.separator : FoundryTheme.fillSubtle, lineWidth: 0.5)
                }
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(result == nil)
        .onHover { hovering in
            isHovering = hovering
            if hovering, hoverHighlightsArmed, let result { onHover(result) }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var controlBackground: Color {
        if isSelected { return FoundryTheme.accentSubtle }
        if isHovering && hoverHighlightsArmed { return FoundryTheme.fillHover }
        return FoundryTheme.fillSubtle
    }
}

private struct LayoutDiagram: View {
    let placement: FoundryDomain.WindowPlacement?
    let isSelected: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: FoundryTheme.Radius.badge, style: .continuous)
                .fill(FoundryTheme.fillHover)
                .overlay {
                    RoundedRectangle(cornerRadius: FoundryTheme.Radius.badge, style: .continuous)
                        .stroke(isSelected ? FoundryTheme.stroke : FoundryTheme.selectionBorder, lineWidth: 1)
                }

            if let placement {
                LayoutPreviewWindowsShape(placement: placement, activeOnly: false)
                    .fill(FoundryTheme.separator)
                LayoutPreviewWindowsShape(placement: placement, activeOnly: true)
                    .fill(isSelected ? FoundryTheme.accent : FoundryTheme.accentStrong)
            }
        }
    }
}

private struct LayoutPreviewWindowsShape: Shape {
    let placement: FoundryDomain.WindowPlacement
    let activeOnly: Bool

    func path(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: 1, dy: 1)
        let inset = max(min(bounds.width, bounds.height) * 0.08, 2)
        let content = bounds.insetBy(dx: inset, dy: inset)
        var path = Path()
        for window in placement.previewWindows(in: content) where window.isActive == activeOnly {
            path.addRoundedRect(
                in: window.frame,
                cornerSize: CGSize(width: FoundryTheme.Radius.tile, height: FoundryTheme.Radius.tile),
                style: .continuous
            )
        }
        return path
    }
}

private struct LayoutPreviewWindow {
    let frame: CGRect
    let isActive: Bool
}

private extension CommandResult {
    var windowPlacement: FoundryDomain.WindowPlacement? {
        (primaryAction.behavior as? TileWindowAction)?.placement
    }
}

private extension FoundryDomain.WindowPlacement {
    var shortTitle: String {
        switch self {
        case .leftHalf: return "Left"
        case .rightHalf: return "Right"
        case .topHalf: return "Top"
        case .bottomHalf: return "Bottom"
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        case .leftThird: return "Left third"
        case .centerThird: return "Center third"
        case .rightThird: return "Right third"
        case .leftTwoThirds: return "Left ⅔"
        case .centerTwoThirds: return "Center ⅔"
        case .rightTwoThirds: return "Right ⅔"
        case .firstFourth: return "First fourth"
        case .secondFourth: return "Second fourth"
        case .thirdFourth: return "Third fourth"
        case .lastFourth: return "Last fourth"
        case .firstThreeFourths: return "Left ¾"
        case .lastThreeFourths: return "Right ¾"
        case .almostMaximize: return "Almost max"
        case .maximizeHeight: return "Full height"
        case .centerHalf: return "Center half"
        case .maximize: return "Maximize"
        case .center: return "Center"
        case .increaseSize: return "Grow"
        case .decreaseSize: return "Shrink"
        case .nudgeLeft: return "Nudge left"
        case .nudgeRight: return "Nudge right"
        case .nudgeUp: return "Nudge up"
        case .nudgeDown: return "Nudge down"
        case .nextDisplay: return "Next display"
        case .previousDisplay: return "Previous display"
        case .restore: return "Restore"
        }
    }

    func previewWindows(in frame: CGRect) -> [LayoutPreviewWindow] {
        let gap = max(min(frame.width, frame.height) * 0.045, 1)
        let halfWidth = frame.width / 2 - gap / 2
        let halfHeight = frame.height / 2 - gap / 2
        let thirdWidth = frame.width / 3 - gap * 2 / 3

        switch self {
        case .leftHalf:
            return [
                LayoutPreviewWindow(frame: CGRect(x: frame.minX, y: frame.minY, width: halfWidth, height: frame.height), isActive: true),
                LayoutPreviewWindow(frame: CGRect(x: frame.midX + gap / 2, y: frame.minY, width: halfWidth, height: frame.height), isActive: false)
            ]
        case .rightHalf:
            return [
                LayoutPreviewWindow(frame: CGRect(x: frame.minX, y: frame.minY, width: halfWidth, height: frame.height), isActive: false),
                LayoutPreviewWindow(frame: CGRect(x: frame.midX + gap / 2, y: frame.minY, width: halfWidth, height: frame.height), isActive: true)
            ]
        case .topHalf:
            return [
                LayoutPreviewWindow(frame: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: halfHeight), isActive: true),
                LayoutPreviewWindow(frame: CGRect(x: frame.minX, y: frame.midY + gap / 2, width: frame.width, height: halfHeight), isActive: false)
            ]
        case .bottomHalf:
            return [
                LayoutPreviewWindow(frame: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: halfHeight), isActive: false),
                LayoutPreviewWindow(frame: CGRect(x: frame.minX, y: frame.midY + gap / 2, width: frame.width, height: halfHeight), isActive: true)
            ]
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            let frames = [
                CGRect(x: frame.minX, y: frame.minY, width: halfWidth, height: halfHeight),
                CGRect(x: frame.midX + gap / 2, y: frame.minY, width: halfWidth, height: halfHeight),
                CGRect(x: frame.minX, y: frame.midY + gap / 2, width: halfWidth, height: halfHeight),
                CGRect(x: frame.midX + gap / 2, y: frame.midY + gap / 2, width: halfWidth, height: halfHeight)
            ]
            let activeIndex: Int
            switch self {
            case .topLeft: activeIndex = 0
            case .topRight: activeIndex = 1
            case .bottomLeft: activeIndex = 2
            case .bottomRight: activeIndex = 3
            default: activeIndex = 0
            }
            return frames.enumerated().map { index, frame in
                LayoutPreviewWindow(frame: frame, isActive: index == activeIndex)
            }
        case .leftThird, .centerThird, .rightThird:
            let frames = [
                CGRect(x: frame.minX, y: frame.minY, width: thirdWidth, height: frame.height),
                CGRect(x: frame.minX + frame.width / 3 + gap / 3, y: frame.minY, width: thirdWidth, height: frame.height),
                CGRect(x: frame.maxX - frame.width / 3 + gap / 3, y: frame.minY, width: thirdWidth, height: frame.height)
            ]
            let activeIndex: Int
            switch self {
            case .leftThird: activeIndex = 0
            case .centerThird: activeIndex = 1
            case .rightThird: activeIndex = 2
            default: activeIndex = 0
            }
            return frames.enumerated().map { index, frame in
                LayoutPreviewWindow(frame: frame, isActive: index == activeIndex)
            }
        case .leftTwoThirds, .centerTwoThirds, .rightTwoThirds, .firstFourth, .secondFourth, .thirdFourth, .lastFourth, .firstThreeFourths,
            .lastThreeFourths, .centerHalf:
            guard let (start, fraction) = columnSpan else { return [] }
            let active = CGRect(x: frame.minX + frame.width * start, y: frame.minY, width: frame.width * fraction, height: frame.height)
            let leading = CGRect(x: frame.minX, y: frame.minY, width: active.minX - frame.minX - gap, height: frame.height)
            let trailing = CGRect(x: active.maxX + gap, y: frame.minY, width: frame.maxX - active.maxX - gap, height: frame.height)
            return [leading, trailing].filter { $0.width > gap }.map { LayoutPreviewWindow(frame: $0, isActive: false) }
                + [LayoutPreviewWindow(frame: active, isActive: true)]
        case .maximize:
            return [LayoutPreviewWindow(frame: frame, isActive: true)]
        case .almostMaximize:
            return [LayoutPreviewWindow(frame: frame.insetBy(dx: frame.width * 0.06, dy: frame.height * 0.06), isActive: true)]
        case .maximizeHeight:
            return [LayoutPreviewWindow(frame: frame.insetBy(dx: frame.width * 0.3, dy: 0), isActive: true)]
        case .center:
            return [LayoutPreviewWindow(frame: frame.insetBy(dx: frame.width * 0.22, dy: frame.height * 0.20), isActive: true)]
        case .restore:
            return [LayoutPreviewWindow(frame: frame.insetBy(dx: frame.width * 0.25, dy: frame.height * 0.23), isActive: true)]
        case .increaseSize, .decreaseSize, .nudgeLeft, .nudgeRight, .nudgeUp, .nudgeDown, .nextDisplay, .previousDisplay:
            return []
        }
    }
}
