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

