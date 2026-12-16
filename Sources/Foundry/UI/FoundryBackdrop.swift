import SwiftUI

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    let state: NSVisualEffectView.State

    init(
        material: NSVisualEffectView.Material = .popover,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        state: NSVisualEffectView.State = .active
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.state = state
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
    }
}

struct FoundryBackdrop: View {
    var intensity: Double = 0.72
    var isOpaque = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.foundryIncreaseContrast) private var increaseContrast

    private var panelWash: Color {
        let strength = increaseContrast ? 1 : min(1, max(0, intensity))
        return colorScheme == .dark
            ? FoundryTheme.Backdrop.darkTint.opacity(FoundryTheme.Backdrop.darkWash * strength)
            : FoundryTheme.light(FoundryTheme.Backdrop.lightWash * strength)
    }

    var body: some View {
        ZStack {
            if isOpaque {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(
                    colors: [
                        FoundryTheme.primary(FoundryTheme.Backdrop.glowTop * intensity),
                        FoundryTheme.primary(FoundryTheme.Backdrop.glowMid * intensity),
                        Color.clear,
                    ],
                    startPoint: .top,
                    endPoint: .center
                )
            } else {
                #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: FoundryTheme.Panel.shape)
                } else {
                    legacyGlass
                }
                #else
                legacyGlass
                #endif
                panelWash
                FoundryTheme.Backdrop.sheen
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var legacyGlass: some View {
        VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
    }
}
