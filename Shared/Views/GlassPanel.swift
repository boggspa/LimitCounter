import SwiftUI
#if os(macOS)
import AppKit
#endif


// MARK: - GlassPanel

public struct GlassPanel<S: InsettableShape>: View {
    let style: AppChromeStyle
    let accent: Color
    let shape: S
    let intensity: GlassIntensity

    public init(style: AppChromeStyle = .panel, accent: Color = .white, shape: S, intensity: GlassIntensity = .dashboard) {
        self.style = style
        self.accent = accent
        self.shape = shape
        self.intensity = intensity
    }

    public var body: some View {
        materialLayer
        .overlay(
            Group {
                if style != .bare {
                    shape
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(baseTintOpacity),
                                    accent.opacity(accentTintOpacity),
                                    Color.clear,
                                    Color.black.opacity(0.18)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .blendMode(.softLight)
                }
            }
        )
            .overlay(style == .bare ? nil : highlight)
            .overlay(style == .bare ? nil : border)
            .shadow(color: Color.black.opacity(style == .bare ? 0 : shadowOpacity), radius: shadowRadius, y: shadowYOffset)
    }

    private var materialDarkeningOpacity: Double {
        switch style {
        case .panel: return 0.07 * intensity.panelDarkeningScale  // was 0.50 → 0.18 → 0.07 — pushed for highly-transparent provider/heatmap cards (effective ~5.7% charcoal at dashboard intensity)
        case .header: return 0.42 * intensity.panelDarkeningScale
        case .hud: return 0.48 * intensity.panelDarkeningScale     // HUD pills (refresh/settings) stay denser to remain readable as controls
        case .darkPanel: return 0
        case .bare: return 0
        }
    }

    private var baseTintOpacity: Double {
        switch style {
        case .panel: return 0.030
        case .header: return 0.040
        case .hud: return 0.045
        case .darkPanel: return 0.020
        case .bare: return 0
        }
    }

    private var accentTintOpacity: Double {
        switch style {
        case .panel: return 0.040
        case .header: return 0.050
        case .hud: return 0.070
        case .darkPanel: return 0.030
        case .bare: return 0
        }
    }

    private var shadowOpacity: Double {
        switch style {
        case .panel: return 0.28 * intensity.shadowScale
        case .header: return 0.22 * intensity.shadowScale
        case .hud: return 0.32 * intensity.shadowScale
        case .darkPanel: return 0.34 * intensity.shadowScale
        case .bare: return 0
        }
    }

    private var shadowRadius: CGFloat {
        switch style {
        case .panel: return 22
        case .header: return 18
        case .hud: return 26
        case .darkPanel: return 28
        case .bare: return 0
        }
    }

    private var shadowYOffset: CGFloat {
        switch style {
        case .panel: return 8
        case .header: return 6
        case .hud: return 10
        case .darkPanel: return 14
        case .bare: return 0
        }
    }

    @ViewBuilder
    private var highlight: some View {
        shape
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(style == .darkPanel ? 0.16 : 0.22),
                        Color.white.opacity(style == .darkPanel ? 0.035 : 0.055),
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1
            )
            .blendMode(BlendMode.screen)
    }

    @ViewBuilder
    private var border: some View {
        shape
            .strokeBorder(Color.white.opacity(borderOpacity), lineWidth: 1)
            .blendMode(BlendMode.overlay)
    }

    private var borderOpacity: Double {
        switch style {
        case .panel: return 0.115 * intensity.borderScale
        case .header: return 0.13 * intensity.borderScale
        case .hud: return 0.15 * intensity.borderScale
        case .darkPanel: return 0.08 * intensity.borderScale
        case .bare: return 0
        }
    }

    @ViewBuilder
    private var materialLayer: some View {
        if style == .bare {
            shape.fill(Color.clear)
        } else if #available(macOS 26.0, iOS 26.0, *) {
            // Liquid Glass on macOS 26+ / iOS 26+ — Dock-style backing.
            //
            // The layering is order-sensitive. The macOS 26 Dock and
            // Control Center use a `.regularMaterial` (or thicker)
            // backing PLUS the Liquid Glass effect on top — that's
            // what gives them their characteristic refractive-with-
            // body look. We mirror that:
            //
            //   1. `.fill(Color.clear)` — shape stays an empty mask
            //   2. `.background(shape.fill(.regularMaterial))` — the
            //      Dock-equivalent material *behind* the glass effect.
            //      Critical that this is in `.background()` rather
            //      than `.fill()` directly, otherwise SwiftUI treats
            //      the material as foreground when `.glassEffect()` is
            //      stacked above it.
            //   3. `.glassEffect(...)` — Liquid Glass adds refraction,
            //      specular highlights, and edge lensing over the
            //      backing.
            //   4. Light charcoal overlay — tunes the perceived
            //      darkness so cards stay readable on bright wallpaper.
            //
            // For `.darkPanel` we use `.thinMaterial` for a slightly
            // heavier presence appropriate to modal/popover chrome.
            // Reverted from `.regularMaterial` back to `.ultraThinMaterial`
            // — even though Apple's Dock uses a thicker backing,
            // stacking `.regularMaterial` under `.glassEffect()` here
            // causes SwiftUI to composite the glass over the
            // foreground content (text/bars disappear). `.thinMaterial`
            // exhibits the same issue. `.ultraThinMaterial` is the
            // only system material that survives the
            // background-of-`.glassEffect()` composition without
            // inverting z-order.
            shape
                .fill(Color.clear)
                .background(shape.fill(style == .darkPanel ? AnyShapeStyle(.thinMaterial) : AnyShapeStyle(.ultraThinMaterial)))
                .glassEffect(.regular.tint(accent.opacity(nativeGlassTintOpacity)), in: shape)
                .overlay(
                    Group {
                        if style == .darkPanel {
                            ProGlassTheme.ink.opacity(0.40 * intensity.panelDarkeningScale)
                        } else {
                            ProGlassTheme.charcoal.opacity(materialDarkeningOpacity)
                        }
                    }
                    .clipShape(shape)
                )
        } else if style == .darkPanel {
            shape
                .fill(.thinMaterial)
                .overlay(ProGlassTheme.ink.opacity(0.46 * intensity.panelDarkeningScale))
        } else {
            // Pre-macOS-26 fallback: legacy `.ultraThinMaterial` with
            // tunable charcoal darkening (the old chrome).
            shape
                .fill(.ultraThinMaterial)
                .overlay(ProGlassTheme.charcoal.opacity(materialDarkeningOpacity))
        }
    }

    private var nativeGlassTintOpacity: Double {
        switch style {
        case .panel: return 0.045
        case .header: return 0.055
        case .hud: return 0.065
        case .darkPanel: return 0.025
        case .bare: return 0
        }
    }
}

