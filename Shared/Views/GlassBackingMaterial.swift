import SwiftUI
#if os(macOS)
import AppKit
#endif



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
    var anyStyle: AnyShapeStyle? {
        switch self {
        case .none:      return nil
        case .ultraThin: return AnyShapeStyle(.ultraThinMaterial)
        case .thin:      return AnyShapeStyle(.thinMaterial)
        case .regular:   return AnyShapeStyle(.regularMaterial)
        case .thick:     return AnyShapeStyle(.thickMaterial)
        }
    }
}

