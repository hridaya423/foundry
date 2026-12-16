import AppKit
import SwiftUI

enum FoundryMaterialRendering: Equatable {
    case nativeGlass
    case legacyVisualEffect
    case opaque
}

enum FoundryMaterialPolicy {
    static func rendering(osMajorVersion: Int, reduceTransparency: Bool) -> FoundryMaterialRendering {
        if reduceTransparency { return .opaque }
        return osMajorVersion >= 26 ? .nativeGlass : .legacyVisualEffect
    }

    static func currentRendering(reduceTransparency: Bool) -> FoundryMaterialRendering {
        rendering(
            osMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            reduceTransparency: reduceTransparency
        )
    }
}

/// SwiftUI exposes no macOS environment key for Increase Contrast, so Foundry
/// carries its own: `FoundryIncreaseContrastRoot` feeds
/// `NSWorkspace.accessibilityDisplayShouldIncreaseContrast` into the tree and
/// keeps it live off `accessibilityDisplayOptionsDidChangeNotification`.
private enum FoundryIncreaseContrastKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var foundryIncreaseContrast: Bool {
        get { self[FoundryIncreaseContrastKey.self] }
        set { self[FoundryIncreaseContrastKey.self] = newValue }
    }
}

struct FoundryIncreaseContrastRoot<Content: View>: View {
    @State private var increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    @ViewBuilder var content: Content

    var body: some View {
        content
            .environment(\.foundryIncreaseContrast, increaseContrast)
            .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)) { _ in
                increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            }
    }
}

/// The whole visual vocabulary: an eight-style text ramp, a glyph scale for
/// SF Symbols and emoji, semantic colours over dynamic system colours, and
/// the 4/8/12/16/24 spacing scale. `lint-design.sh` keeps raw `.system(size:`,
/// `Color(red:` and `opacity(0.` literals out of every other file.
enum FoundryTheme {
    // MARK: Type ramp — eight text styles, 11 pt minimum

    /// 20/regular — panel title, search field, display readouts.
    static let title = Font.system(size: 20, weight: .regular)
    /// 13/medium — row titles and primary controls.
    static let body = Font.system(size: 13, weight: .medium)
    /// 13/regular — subtitles and secondary controls.
    static let bodySecondary = Font.system(size: 13, weight: .regular)
    /// 11/medium — metadata, badges, section headers.
    static let caption = Font.system(size: 11, weight: .medium)
    /// 11/semibold — the smallest emphasis (kicker labels).
    static let micro = Font.system(size: 11, weight: .semibold)
    /// 12/regular monospaced — code, paths, hotkey hints.
    static let mono = Font.system(size: 12, weight: .regular, design: .monospaced)
    /// 13.5/medium — launcher result titles, as 1.1 shipped them.
    static let rowTitle = Font.system(size: 13, weight: .medium)
    /// 12/regular — the detail line and kind label under/beside a result.
    static let rowDetail = Font.system(size: 12, weight: .regular)

    /// Glyph sizing for SF Symbols and emoji — not text, so it lives outside
    /// the ramp. Everything else uses one of the text styles above.
    enum Glyph {
        static let xs = Font.system(size: 10)
        static let sm = Font.system(size: 14)
        static let md = Font.system(size: 18)
        static let lg = Font.system(size: 24)
        static let xl = Font.system(size: 30)
        static let hero = Font.system(size: 44)
    }

    enum Strip {
        static let gap: CGFloat = 8
        static let inset: CGFloat = 12
        static let symbolSize: CGFloat = 32
        static let shelfHeight: CGFloat = 40
        static let calendarCapHeight: CGFloat = 7
        static let value = Font.system(size: 20, weight: .semibold).monospacedDigit()
        static let detail = Font.system(size: 12, weight: .medium)
        static let meterLabel = Font.system(size: 12, weight: .medium)
        static let meterValue = Font.system(size: 13, weight: .semibold).monospacedDigit()
        static let meterHeight: CGFloat = 4
        static let dateNumber = Font.system(size: 15, weight: .semibold, design: .rounded)
        static let face = LinearGradient(colors: [.white, Brand.chalkTop], startPoint: .top, endPoint: .bottom)
        static let cap = LinearGradient(colors: [calendarToday, brand], startPoint: .top, endPoint: .bottom)
        static let wash = Color.primary.opacity(0.055)
        static let shape = RoundedRectangle(cornerRadius: Radius.panel - Panel.widgetInset, style: .continuous)
    }

    /// Computed glyph size (e.g. an initial scaled to its icon box) — the
    /// only sanctioned non-fixed `.system(size:)` outside the ramp.
    static func glyph(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight)
    }

    // MARK: Semantic colours — dynamic system colours at tuned opacities

    static let textPrimary = Color.primary.opacity(0.97)
    static let textSecondary = Color.primary.opacity(0.74)
    static let textTertiary = contrastAware(0.56, increased: 0.74)
    static let textQuaternary = contrastAware(0.44, increased: 0.60)

    private static func contrastAware(_ alpha: CGFloat, increased: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { _ in
            NSColor.labelColor.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? increased : alpha)
        })
    }

    /// Barely-there wash for resting surfaces.
    static let fillSubtle = Color.primary.opacity(0.04)
    /// Pointer hover feedback.
    static let fillHover = Color.primary.opacity(0.06)
    /// Active-but-unselected tint (tags, chips).
    static let fillTint = Color.primary.opacity(0.08)
    /// The selected row's fill; `selectionBorder` outlines it.
    static let fillSelected = Color.primary.opacity(0.10)
    static let selectionBorder = Color.primary.opacity(0.15)
    static let highContrastSelection = Color.primary.opacity(0.18)
    static let highContrastSelectionBorder = Color.accentColor
    /// Tracked-caps section headers on the panel.
    static let sectionHeader = textSecondary
    /// Hairlines between rows and surfaces.
    static let separator = Color.primary.opacity(0.12)
    /// The strongest neutral fill (pressed controls, drop zones).
    static let fillEmphasis = selectionBorder
    /// Visible borders around floating surfaces.
    static let stroke = Color.primary.opacity(0.18)

    static let destructive = adaptive(dark: NSColor(red: 1.0, green: 0.42, blue: 0.45, alpha: 1), light: NSColor(red: 0.80, green: 0.15, blue: 0.18, alpha: 1))
    static let calendarToday = Color(red: 1, green: 0.56, blue: 0.31)
    static let meterCPU = adaptive(dark: NSColor(red: 0.99, green: 0.66, blue: 0.41, alpha: 1), light: NSColor(red: 0.74, green: 0.31, blue: 0.09, alpha: 1))
    static let meterRAM = adaptive(dark: NSColor(red: 0.48, green: 0.85, blue: 0.78, alpha: 1), light: NSColor(red: 0.03, green: 0.48, blue: 0.40, alpha: 1))
    static let success = adaptive(dark: NSColor(red: 0.42, green: 0.86, blue: 0.66, alpha: 1), light: NSColor(red: 0.05, green: 0.47, blue: 0.30, alpha: 1))
    static let warning = adaptive(dark: NSColor(red: 1.0, green: 0.72, blue: 0.34, alpha: 1), light: NSColor(red: 0.62, green: 0.36, blue: 0.0, alpha: 1))
    static let accent = adaptive(dark: NSColor(red: 0.42, green: 0.66, blue: 1.0, alpha: 1), light: NSColor(red: 0.10, green: 0.40, blue: 0.90, alpha: 1))

    /// The ground of an opaque Foundry window, near the tone the panel's glass settles at.
    static let windowGround = adaptive(dark: NSColor(white: 0.055, alpha: 1), light: NSColor(white: 0.96, alpha: 1))
    /// Ink drawn on a `textPrimary` fill: a switch knob, a checkmark.
    static let onPrimary = adaptive(dark: NSColor(white: 0.08, alpha: 1), light: .white)
    /// The knob of a switch that is off.
    static let knobOff = adaptive(dark: NSColor(white: 0.62, alpha: 1), light: .white)

    private static func adaptive(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }

    /// Accent at supporting strength — tint chips, selected states.
    static let accentSubtle = accent.opacity(0.10)
    static let accentTintFill = accent.opacity(0.13)
    static let accentStrong = accent.opacity(0.75)

    /// Dim wash behind floating UI (alerts-on-panel).
    static let scrim = Color.black.opacity(0.20)
    /// Heavier dim for modal-on-modal moments.
    static let scrimStrong = Color.black.opacity(0.50)
    static let overlaySurface = Color(nsColor: .windowBackgroundColor)
    static let overlayStroke = Color(nsColor: .separatorColor)
    /// Drop shadows.
    static let shadow = Color.black.opacity(0.28)
    /// Hairline/secondary marks on dark surfaces.
    static let onDarkFaint = Color.white.opacity(0.12)
    static let onLightFaint = Color.black.opacity(0.06)

    /// The backdrop's washes, scaled by Panel contrast.
    enum Backdrop {
        static let darkWash: Double = 0.72
        static let lightWash: Double = 0.66
        static let rim = LinearGradient(
            stops: [
                .init(color: .white.opacity(0.23), location: 0),
                .init(color: .white.opacity(0.12), location: 0.22),
                .init(color: .white.opacity(0.04), location: 0.62),
                .init(color: .white.opacity(0.13), location: 1)
            ], startPoint: .topLeading, endPoint: .bottomTrailing)
        static let sheen = LinearGradient(colors: [.white.opacity(0.035), .clear], startPoint: .top, endPoint: .center)
        static let glowTop: Double = 0.07
        static let glowMid: Double = 0.016
    }

    /// Computed dark/light alpha — e.g. `dark(0.46 * intensity)` — for the
    /// rare site whose alpha is derived rather than constant.
    static func dark(_ alpha: Double) -> Color { Color.black.opacity(alpha) }
    static func light(_ alpha: Double) -> Color { Color.white.opacity(alpha) }
    static func primary(_ alpha: Double) -> Color { Color.primary.opacity(alpha) }

    /// Named opacity constants for `Color`/view `.opacity(_:)` calls whose
    /// receiver is a variable — `level.tint.opacity(FoundryTheme.Alpha.tint)` and friends.
    enum Alpha {
        static let subtle: Double = 0.10
        static let tint: Double = 0.13
        static let half: Double = 0.5
        static let strong: Double = 0.75
        static let faint: Double = 0.95
        static let pressed: Double = 0.7
    }

    /// Foundry's brand orange — wordmark glow, celebration accents.
    static let brand = Color(red: 0.98, green: 0.39, blue: 0.16)
    /// The confetti palette, tuned to read on both dark and light glass.
    static let confettiColors: [Color] = [
        brand,
        Color(red: 1.00, green: 0.62, blue: 0.23),
        Color(red: 1.00, green: 0.84, blue: 0.35),
        Color(red: 0.42, green: 0.76, blue: 0.53),
        Color(red: 0.45, green: 0.62, blue: 0.97),
        Color(red: 0.80, green: 0.55, blue: 0.97),
        Color(red: 1.00, green: 0.56, blue: 0.66),
    ]

    /// Near-solid primary for the one prominent control per surface.
    static let textOnDarkSurface = Color.white.opacity(0.97)

    // MARK: Spacing — 4/8/12/16/24

    enum Motion {
        static let press = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.10)
        static let release = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)
        static let hover = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.10)
        static let state = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.14)
        static let overlayIn = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.15)
        static let overlayOut = Animation.timingCurve(0.4, 0, 1, 1, duration: 0.10)
        static let enterScale: CGFloat = 0.98
        static let pressScale: CGFloat = 0.97
        static let progress = Animation.linear(duration: 0.18)
        static let pulse = Animation.easeInOut(duration: 0.5)
        static let exitDuration: TimeInterval = 0.06
        static let toastInDuration: TimeInterval = 0.12
        static let toastHold: Duration = .seconds(1.6)
        static let toastOutDuration: TimeInterval = 0.18
    }

    enum Spacing {
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
    }

    // MARK: Radii — 6 badge, 8 control, 10 row, 14 overlay, 26 panel

    enum Radius {
        static let tile: CGFloat = 2
        static let badge: CGFloat = 6
        static let control: CGFloat = 8
        static let row: CGFloat = 10
        static let overlay: CGFloat = 14
        static let popover: CGFloat = 18
        static let panel: CGFloat = 26
    }

    static let hairline: CGFloat = 1

    enum Control {
        static let track: CGFloat = 4
        static let glyph: CGFloat = 18
        static let line: CGFloat = 20
        static let mini: CGFloat = 24
        static let compact: CGFloat = 30
        static let field: CGFloat = 36
        static let row: CGFloat = 40
        static let rowTall: CGFloat = 48
        static let rowDouble: CGFloat = 52
        static let editor: CGFloat = 88
        static let preview: CGFloat = 112
        static let settingsColumn: CGFloat = 140
    }

    enum Panel {
        static let shape = RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
        static let width: CGFloat = 750
        static let headerHeight: CGFloat = 64
        static let widgetHeight: CGFloat = 64
        static let widgetInset: CGFloat = 8
        static let featureHeight: CGFloat = 495
        static let resultHeight: CGFloat = 38
        static let resultInset: CGFloat = 8
        static let resultMargin: CGFloat = 8
        static let resultIcon: CGFloat = 22
        static let resultLeading = 2 * resultInset
        static let expandedHeight = headerHeight + 9 * resultHeight + 2 * resultMargin + footerHeight
        static let footerHeight: CGFloat = 52
        static let footerControl: CGFloat = 36
        /// 14/regular for a result's title, subtitle and kind, as Raycast sets them.
        static let resultTitle = Font.system(size: 14, weight: .regular)
        static let dropSpacing: CGFloat = 2
        static let dropInset: CGFloat = 10

        static func dropChooserHeight(rows: Int) -> CGFloat {
            Control.row + Control.field * CGFloat(rows) + dropSpacing * CGFloat(max(0, rows - 1)) + dropInset
        }
    }

    /// The website's language (anvil/app/foundry/foundry.css) for brand
    /// surfaces: onboarding. Always dark, set in Geist, closed by an orange
    /// full stop.
    enum Brand {
        static let ink = Color(red: 0.059, green: 0.051, blue: 0.047)
        static let inkGlow = Color(red: 0.090, green: 0.075, blue: 0.059)
        static let text = Color(red: 0.933, green: 0.906, blue: 0.867)
        static let muted = Color(red: 0.741, green: 0.706, blue: 0.667)
        static let faint = Color(red: 0.522, green: 0.490, blue: 0.455)
        static let line = Color(red: 0.282, green: 0.251, blue: 0.224)
        static let rowTop = Color(red: 0.141, green: 0.125, blue: 0.110)
        static let accent = Color(red: 0.980, green: 0.392, blue: 0.157)
        static let accentDeep = Color(red: 0.941, green: 0.294, blue: 0.063)
        static let accentChip = ink.opacity(0.14)
        static let accentGlow = accent.opacity(0.22)
        static let accentSide = Color(red: 0.600, green: 0.184, blue: 0.039)
        static let tileIdle = Color(red: 0.227, green: 0.200, blue: 0.176)
        static let tileDone = Color(red: 0.420, green: 0.373, blue: 0.329)
        static let chalkTop = Color(red: 0.949, green: 0.925, blue: 0.875)
        static let chalkMid = Color(red: 0.890, green: 0.859, blue: 0.800)
        static let chalkBottom = Color(red: 0.824, green: 0.780, blue: 0.702)
        static let chalkSideTop = Color(red: 0.663, green: 0.616, blue: 0.541)
        static let chalkSideBottom = Color(red: 0.522, green: 0.478, blue: 0.412)
        static let chalkHighlight = Color.white.opacity(0.75)
        static let chalkEdge = Color(red: 0.471, green: 0.412, blue: 0.333).opacity(0.25)
        static let legend = Color(red: 0.165, green: 0.141, blue: 0.122)
        static let keyShadow = Color.black.opacity(0.6)
        static let keyIdleTop = Color(red: 0.106, green: 0.092, blue: 0.082)
        static let keyIdleBottom = Color(red: 0.086, green: 0.075, blue: 0.067)
        static let keyIdleEdge = Color(red: 0.149, green: 0.129, blue: 0.114)
        static let keyIdleLegend = Color(red: 0.275, green: 0.247, blue: 0.220)
        static let keyIdleBase = Color(red: 0.039, green: 0.035, blue: 0.031)
        static let tileShadow = Color.black.opacity(0.4)

        static let display = Font.custom("Geist-Regular", size: 40)
        static let displayLarge = Font.custom("Geist-Regular", size: 50)
        static let lead = Font.custom("Geist-Regular", size: 16)
        static let rowTitle = Font.custom("Geist-Medium", size: 16)
        static let rowDetail = Font.custom("Geist-Regular", size: 14)
        static let button = Font.custom("Geist-Medium", size: 16)
        static let quiet = Font.custom("Geist-Regular", size: 15)
        static let kbd = Font.custom("Geist-Medium", size: 13)
        static let keyGlyph = Font.custom("Geist-Regular", size: 14)
        static let keyName = Font.custom("Geist-Medium", size: 8.5)

        /// Onboarding motion. One strong ease-out curve, no overshoot:
        /// press answers at once, state changes settle, entrances stay short.
        enum Motion {
            static let press = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.12)
            static let release = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.22)
            static let state = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.22)
            static let enter = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.45)
            static let step = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.3)
            static let stagger = 0.05
            static let rise: CGFloat = 6
        }

        static let displayTracking: CGFloat = -1.8
        static let displayLargeTracking: CGFloat = -2.3
        static let bodyTracking: CGFloat = -0.16

        /// Geist ships inside the app's resource bundle; registering it once
        /// makes the `Font.custom` names above resolve.
        static let registerFonts: Void = {
            let urls = ["Geist-Light", "Geist-Regular", "Geist-Medium"]
                .compactMap { Bundle.packagedResources?.url(forResource: $0, withExtension: "ttf") }
            CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
        }()
    }
}

extension AgentSessionStatus {
    /// The one agent-status palette — previously duplicated in the shelf and
    /// the home accessory strip.
    var color: Color {
        switch self {
        case .working, .running: FoundryTheme.success
        case .needsInput: FoundryTheme.warning
        case .reviewReady, .completed: FoundryTheme.accent
        case .planning: Color(red: 0.70, green: 0.62, blue: 1.0)
        case .failed: FoundryTheme.destructive
        case .idle, .recent: FoundryTheme.textQuaternary
        }
    }
}

extension RelativeDateTimeFormatter {
    @MainActor static let abbreviated: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}
