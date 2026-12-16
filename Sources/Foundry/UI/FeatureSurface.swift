import AppKit
import SwiftUI
import FoundryDomain


struct FeatureHeader<Content: View, Trailing: View>: View {
    let showBack: Bool
    let onBack: () -> Void
    var showsHairline = true
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    init(showBack: Bool, onBack: @escaping () -> Void, showsHairline: Bool = true,
         @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.showBack = showBack
        self.onBack = onBack
        self.showsHairline = showsHairline
        self.content = content()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: showBack ? 10 : FoundryTheme.Spacing.sm) {
            if showBack {
                FoundryIconButton(
                    systemName: "chevron.left",
                    accessibilityLabel: "Back to Home",
                    action: onBack
                )
            }
            content
            trailing
        }
        .padding(.leading, showBack ? 16 : FoundryTheme.Panel.resultLeading)
        .padding(.trailing, FoundryTheme.Spacing.sm)
        .frame(height: FoundryTheme.Panel.headerHeight)
        .background(Color.clear)
        .overlay(alignment: .bottom) {
            if showsHairline {
                LinearGradient(
                    colors: [FoundryTheme.fillTint, FoundryTheme.fillSubtle, Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: FoundryTheme.Control.track)
            }
        }
    }
}

struct FeatureTitle: View {
    let symbol: String
    let title: LocalizedStringResource
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(FoundryTheme.Glyph.sm)
                .foregroundStyle(FoundryTheme.textTertiary)
            Text(title)
                .font(FoundryTheme.title)
                .foregroundStyle(FoundryTheme.textPrimary)
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(FoundryTheme.caption)
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .padding(.horizontal, FoundryTheme.Spacing.xs)
                    .frame(height: FoundryTheme.Control.line)
                    .background(FoundryTheme.fillTint, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
struct FooterActionSpec {
    let label: LocalizedStringResource
    let keys: String
    var emphasized = false
    var perform: (() -> Void)?

    static let home = FooterActionSpec(label: "Home", keys: "esc")
    static let actions = FooterActionSpec(label: "Actions", keys: "⌘K")
}

struct PanelFooter<Status: View>: View {
    var status: Status
    var actions: [FooterActionSpec]
    var leadingAccessory: AnyView?
    var openSettings: () -> Void = {}
    var openWelcomeGuide: (() -> Void)?

    init(actions: [FooterActionSpec], leadingAccessory: AnyView? = nil,
         openSettings: @escaping () -> Void = {}, openWelcomeGuide: (() -> Void)? = nil,
         @ViewBuilder status: () -> Status) {
        self.status = status()
        self.actions = actions
        self.leadingAccessory = leadingAccessory
        self.openSettings = openSettings
        self.openWelcomeGuide = openWelcomeGuide
    }

    var body: some View {
        HStack(spacing: 0) {
            if let leadingAccessory {
                leadingAccessory
                    .padding(.horizontal, 8)
            } else {
                FoundryMenuButton(openSettings: openSettings, openWelcomeGuide: openWelcomeGuide)
            }

            status
                .padding(.horizontal, 12)

            Spacer(minLength: 8)

            if actions.first?.perform != nil {
                HStack(spacing: 0) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { index, spec in
                        if index > 0 { Divider().frame(height: FoundryTheme.Control.glyph) }
                        Button {
                            spec.perform?()
                        } label: {
                            FooterAction(spec: spec)
                                .padding(.horizontal, FoundryTheme.Spacing.sm)
                                .frame(height: FoundryTheme.Panel.footerControl)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(FoundryQuietButtonStyle(highlightsOnHover: true))
                    }
                }
                .background(FoundryTheme.fillHover, in: Capsule())
                .overlay(Capsule().strokeBorder(FoundryTheme.fillTint, lineWidth: FoundryTheme.hairline))
                .clipShape(Capsule())
            } else {
                HStack(spacing: 12) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, spec in
                        FooterAction(spec: spec)
                    }
                }
            }
        }
        .padding(.horizontal, FoundryTheme.Panel.resultInset)
        .frame(height: FoundryTheme.Panel.footerHeight)
    }
}

extension PanelFooter where Status == EmptyView {
    init(actions: [FooterActionSpec], leadingAccessory: AnyView? = nil,
         openSettings: @escaping () -> Void = {}, openWelcomeGuide: (() -> Void)? = nil) {
        self.init(actions: actions, leadingAccessory: leadingAccessory,
                  openSettings: openSettings, openWelcomeGuide: openWelcomeGuide,
                  status: { EmptyView() })
    }
}

struct FoundryMenuButton: View {
    var openSettings: () -> Void = {}
    var openWelcomeGuide: (() -> Void)? = nil

    var body: some View {
        Menu {
            Button("Settings…") { openSettings() }
                .keyboardShortcut(",", modifiers: .command)
            if let openWelcomeGuide {
                Button("Welcome Guide") { openWelcomeGuide() }
            }
            Divider()
            Button("Quit Foundry") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(FoundryTheme.Glyph.sm)
                .foregroundStyle(FoundryTheme.textSecondary)
                .frame(width: FoundryTheme.Panel.footerControl, height: FoundryTheme.Panel.footerControl)
                .background(FoundryTheme.fillHover, in: Circle())
                .overlay(Circle().strokeBorder(FoundryTheme.fillTint, lineWidth: FoundryTheme.hairline))
        }
        .menuStyle(.button)
        .buttonStyle(FoundryQuietButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Foundry menu")
        .help("Settings and Quit")
    }
}

struct KeycapHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(FoundryTheme.caption)
            .foregroundStyle(FoundryTheme.textSecondary)
            .multilineTextAlignment(.center)
            .baselineOffset(-0.5)
            .padding(.horizontal, 5)
            .frame(minWidth: 19, minHeight: 19)
            .background(FoundryTheme.fillTint, in: RoundedRectangle(cornerRadius: FoundryTheme.Radius.badge, style: .continuous))
            .fixedSize()
            .accessibilityLabel(HotkeyFormatter.spoken(text))
    }
}

struct FooterAction: View {
    let spec: FooterActionSpec

    var body: some View {
        HStack(spacing: 6) {
            Text(spec.label)
                .font(FoundryTheme.bodySecondary)
                .lineLimit(1)
                .foregroundStyle(spec.emphasized ? FoundryTheme.textPrimary : FoundryTheme.textSecondary)
            KeycapHint(text: spec.keys)
        }
    }
}

struct InlineNotice: View {
    enum Level {
        case info, success, warning, error

        var tint: Color {
            switch self {
            case .info: FoundryTheme.textSecondary
            case .success: FoundryTheme.success
            case .warning: FoundryTheme.warning
            case .error: FoundryTheme.destructive
            }
        }

        var defaultSymbol: String {
            switch self {
            case .info: "info.circle"
            case .success: "checkmark.circle"
            case .warning, .error: "exclamationmark.triangle"
            }
        }
    }

    let level: Level
    let text: LocalizedStringResource
    var symbol: String? = nil
    var actionTitle: LocalizedStringResource? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 9) {
            Label {
                Text(text).foregroundStyle(FoundryTheme.textPrimary)
            } icon: {
                Image(systemName: symbol ?? level.defaultSymbol).foregroundStyle(level.tint)
            }
            .font(FoundryTheme.bodySecondary)
            .frame(maxWidth: .infinity, alignment: .leading)

            if let actionTitle, let action {
                Button(action: action) {
                    Text(String(localized: actionTitle))
                        .font(FoundryTheme.micro)
                        .foregroundStyle(FoundryTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(FoundryTheme.fillTint, in: RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(level.tint.opacity(FoundryTheme.Alpha.subtle))
        .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
    }
}
