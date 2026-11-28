import SwiftUI
#if os(macOS)
import AppKit
#endif


// MARK: - View

/// Card background modifier that applies the **Apple-recommended
/// Liquid Glass layering** on macOS 26+ / iOS 26+:
///
/// ```
/// content (text, bars, icons)
///   ↑ on top of
/// .glassEffect(.regular.tint(...))  ← refractive surround on the view itself
///   ↑ on top of
/// background charcoal overlay (tunable darkness)
///   ↑ on top of
/// background material (.regularMaterial for Dock-like body)
/// ```
///
/// Crucially, `.glassEffect()` is applied **directly on the view**,
/// not via a `.background(GlassPanel(...))` wrapper. The legacy
/// background-of-`.glassEffect()` approach inverted z-order and
/// hid card content when the backing material was thicker than
/// `.ultraThinMaterial`. Applying glass at the container level lets
/// us use `.regularMaterial` (Dock material) without burying content.
///
/// Falls back to the legacy `GlassPanel` background on pre-macOS-26.
public extension View {
    @ViewBuilder
    func glassCardBackground(
        accent: Color = .white,
        cornerRadius: CGFloat = 16,
        intensity: GlassIntensity = .dashboard,
        style: AppChromeStyle = .panel,
        // Default tuned to `.none`: the parent `LiquidGlassBackdrop`
        // already supplies the window-level material, so adding a
        // second one here would stack frosts and produce the
        // "double-blur" look that defeats transparency. The
        // `.glassEffect()` modifier handles the per-card visual
        // texture on its own. Callers presenting cards over a
        // non-frosted surface can override with `.ultraThin` / `.thin`
        // / `.regular` / `.thick`.
        material: GlassBackingMaterial = .none
    ) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            modifier(LiquidGlassCardModifier(
                accent: accent,
                cornerRadius: cornerRadius,
                intensity: intensity,
                style: style,
                material: material
            ))
        } else {
            background(
                GlassPanel(
                    style: style,
                    accent: accent,
                    shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                    intensity: intensity
                )
            )
        }
    }
}


// MARK: - View

/// Button chrome for surfaces that sit on the glass cards.
///
/// `.glass` is a macOS 26 button style with no earlier equivalent, so it has to
/// be reached through a runtime branch — and the branch has to be real rather
/// than an `@available` annotation on a type that gets built unconditionally,
/// because a post-26 symbol is weak-imported at a lower deployment target and
/// binds to NULL at runtime instead of failing to link.
///
/// The pre-26 fallback is deliberately the plain system bordered style. It is
/// the honest substitute rather than a good one: nothing before 26 can sample
/// what is behind a button, so a chrome that matches the frosted cards around it
/// is a design problem, not a one-line default. It is isolated here so that
/// problem has exactly one place to be solved.
public extension View {
    @ViewBuilder
    func glassButtonStyle() -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }
}


// MARK: - GlassBackingMaterial

/// Choice of backing material for the Liquid Glass card.
///
/// **`.none`** is the recommended default when the parent surface
/// (`LiquidGlassBackdrop`) already supplies a material — adding a
/// second material here just stacks frosts, producing the "double
/// blur" look where cards become opaque even at low charcoal
/// overlay. The `.glassEffect()` modifier provides its own visual
/// texture so cards don't go invisible without a material.
///
/// Use `.ultraThin` / `.thin` / `.regular` / `.thick` when the card
/// is presented over a non-frosted surface (e.g. a popover with no
/// `LiquidGlassBackdrop`) and needs its own backing.
public enum GlassBackingMaterial {
    case none
    case ultraThin
    case thin
    case regular
    case thick

    @available(macOS 26.0, iOS 26.0, *)
    fileprivate var anyStyle: AnyShapeStyle? {
        switch self {
        case .none:      return nil
        case .ultraThin: return AnyShapeStyle(.ultraThinMaterial)
        case .thin:      return AnyShapeStyle(.thinMaterial)
        case .regular:   return AnyShapeStyle(.regularMaterial)
        case .thick:     return AnyShapeStyle(.thickMaterial)
        }
    }
}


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


// MARK: - GlassCardContainer

public struct GlassCardContainer<Content: View>: View {
    let style: AppChromeStyle
    let accent: Color
    let cornerRadius: CGFloat
    let intensity: GlassIntensity
    @ViewBuilder let content: Content

    public init(
        style: AppChromeStyle = .panel,
        accent: Color = .white,
        cornerRadius: CGFloat = 24,
        intensity: GlassIntensity = .dashboard,
        @ViewBuilder content: () -> Content
    ) {
        self.style = style
        self.accent = accent
        self.cornerRadius = cornerRadius
        self.intensity = intensity
        self.content = content()
    }

    @ViewBuilder
    public var body: some View {
        if style == .bare {
            content.padding(0)
        } else {
            content
                .padding(10)
                .glassCardBackground(
                    accent: accent,
                    cornerRadius: cornerRadius,
                    intensity: intensity,
                    style: style
                )
        }
    }
}


// MARK: - TransparentWindowConfigurator

public struct TransparentWindowConfigurator: NSViewRepresentable {
    public var cornerRadius: CGFloat = 22

    public init(cornerRadius: CGFloat = 22) {
        self.cornerRadius = cornerRadius
    }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            configure(view.window)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(nsView.window)
        }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        window.isOpaque = false
        window.backgroundColor = NSColor(red: 0.02, green: 0.025, blue: 0.04, alpha: 0.30)
        window.hasShadow = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        // Only the dashboard's dedicated titlebar strip should move this
        // window. Background dragging also claims drags that start on meters.
        window.isMovableByWindowBackground = false

        if let contentView = window.contentView {
            contentView.wantsLayer = true
            if contentView.layer == nil {
                contentView.makeBackingLayer()
            }
            contentView.layer?.backgroundColor = NSColor(red: 0.018, green: 0.022, blue: 0.032, alpha: 0.20).cgColor
            contentView.layer?.cornerRadius = cornerRadius
            contentView.layer?.cornerCurve = .continuous
            contentView.layer?.masksToBounds = true
        }
    }
}

