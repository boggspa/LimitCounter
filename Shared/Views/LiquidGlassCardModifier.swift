import SwiftUI
#if os(macOS)
import AppKit
#endif



// MARK: - LiquidGlassCardModifier

@available(macOS 26.0, iOS 26.0, *)
struct LiquidGlassCardModifier: ViewModifier {
    let accent: Color
    let cornerRadius: CGFloat
    let intensity: GlassIntensity
    let style: AppChromeStyle
    let material: GlassBackingMaterial

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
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

    private var charcoalOverlayOpacity: Double {
        // Card panels stay nearly clear so the wallpaper / window
        // contents behind the app show through; `.hud` and `.darkPanel`
        // keep more body to read clearly as controls / modal chrome.
        switch style {
        case .panel: return 0.008 * intensity.panelDarkeningScale  // was 0.07 → 0.035 → 0.015 → 0.008 — cards on the verge of pure-glass; layout carries readability
        case .header: return 0.06 * intensity.panelDarkeningScale
        case .hud: return 0.18 * intensity.panelDarkeningScale
        case .darkPanel: return 0.30 * intensity.panelDarkeningScale
        case .bare: return 0
        }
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

    private var shadowOpacity: Double {
        switch style {
        case .panel: return 0.28 * intensity.shadowScale
        case .header: return 0.22 * intensity.shadowScale
        case .hud: return 0.32 * intensity.shadowScale
        case .darkPanel: return 0.34 * intensity.shadowScale
        case .bare: return 0
        }
    }

    func body(content: Content) -> some View {
        // Backgrounds stack BEHIND content: first applied is closest
        // to content, later ones go further back. We put the charcoal
        // closer (just behind content) and the material (if any)
        // further back. When `material == .none`, we skip the second
        // background entirely so cards stay transparent.
        let withBackgrounds = content
            .background(
                shape.fill(ProGlassTheme.charcoal.opacity(charcoalOverlayOpacity))
            )

        let withMaterial = Group {
            if let style = material.anyStyle {
                withBackgrounds.background(shape.fill(style))
            } else {
                withBackgrounds
            }
        }

        return withMaterial
            // `.glassEffect()` is applied to the view itself, NOT as a
            // background — this is the critical difference from the
            // legacy approach. Content stays in the foreground; the
            // glass effect adds refraction + specular around the edge.
            .glassEffect(.regular.tint(accent.opacity(nativeGlassTintOpacity)), in: shape)
            // Edge stroke on top so the card outline reads clearly
            // against busy wallpapers.
            .overlay {
                shape.strokeBorder(Color.white.opacity(borderOpacity), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(shadowOpacity), radius: 22, y: 8)
    }
}

