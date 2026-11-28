import SwiftUI
#if os(macOS)
import AppKit
#endif


// MARK: - LiquidGlassBackdrop

public struct LiquidGlassBackdrop: View {
    let style: AppBackdropStyle
    let intensity: GlassIntensity

    public init(style: AppBackdropStyle = .liquidGlass, intensity: GlassIntensity = .dashboard) {
        self.style = style
        self.intensity = intensity
    }

    public var body: some View {
        Group {
            switch style {
            case .liquidGlass:
                ZStack {
                    // Backdrop material is intensity-dependent:
                    //   • `.dashboard` (the main window) → NO material,
                    //     so the desktop shows through cleanly and the
                    //     per-card `.glassEffect()` does the work.
                    //   • Everything else — `.settings`, `.popover`,
                    //     `.floatingPanel`, `.widget` — KEEPS the
                    //     `.ultraThinMaterial` so config sheets, the
                    //     menu-bar popover, and provider windows stay
                    //     readable. Stripping it globally (an earlier
                    //     change) made those surfaces transparent and
                    //     unusable.
                    if intensity == .dashboard {
                        Color.clear
                    } else {
                        Color.clear
                            .background(.ultraThinMaterial)
                    }

                    ProGlassTheme.ink.opacity(intensity.backdropInkOpacity)

                    LinearGradient(
                        colors: [
                            Color(hex: "#060810").opacity(intensity.ambientGradientOpacity),
                            Color(hex: "#0A1020").opacity(intensity.ambientGradientOpacity),
                            Color(hex: "#111326").opacity(intensity.ambientGradientOpacity * 0.8),
                            Color.black.opacity(intensity.ambientGradientOpacity)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    RadialGradient(
                        colors: [
                            ProGlassTheme.accent.opacity(intensity.accentGlowOpacity),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.78, y: 0.12),
                        startRadius: 12,
                        endRadius: 520
                    )
                    .blendMode(.screen)

                    RadialGradient(
                        colors: [
                            Color(hex: "#6B5CFF").opacity(intensity.accentGlowOpacity * 0.6),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.18, y: 0.08),
                        startRadius: 10,
                        endRadius: 430
                    )
                    .blendMode(.screen)

                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.030),
                            Color.clear,
                            Color.black.opacity(0.18)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .blendMode(.overlay)
                }
            case .darkGlass:
                ZStack {
                    Color.clear
                        .background(.thinMaterial)

                    Color.black.opacity(intensity.darkBackdropInkOpacity)

                    LinearGradient(
                        colors: [
                            Color(hex: "#020308").opacity(intensity.ambientGradientOpacity),
                            Color(hex: "#060913").opacity(intensity.ambientGradientOpacity),
                            Color(hex: "#0B1020").opacity(intensity.ambientGradientOpacity),
                            Color.black.opacity(intensity.ambientGradientOpacity)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    RadialGradient(
                        colors: [
                            ProGlassTheme.accent.opacity(intensity.accentGlowOpacity),
                            Color.clear
                        ],
                        center: .topTrailing,
                        startRadius: 10,
                        endRadius: 400
                    )
                    .blendMode(.screen)

                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.02),
                            Color.clear,
                            Color.black.opacity(0.14)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .blendMode(.overlay)
                }
            case .ultraThinMaterial:
                ZStack {
                    Color.black.opacity(0.12)
                    Color.clear
                        .background(.ultraThinMaterial)
                }
            }
        }
        .ignoresSafeArea()
    }
}

