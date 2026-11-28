import SwiftUI
#if os(macOS)
import AppKit
#endif

public enum AppChromeStyle {
    case panel
    case header
    case hud
    case darkPanel
    case bare
}

public enum AppBackdropStyle {
    case liquidGlass
    case darkGlass
    case ultraThinMaterial
}

public enum GlassIntensity: String, Codable, CaseIterable, Hashable {
    case dashboard
    case popover
    case floatingPanel
    case widget
    case settings

    var backdropInkOpacity: Double {
        switch self {
        case .dashboard: return 0.0  // was 0.34 → 0.10 → 0.04 → 0 — window ink removed entirely for pure see-through dashboard
        case .popover: return 0.28
        case .floatingPanel: return 0.24
        case .widget: return 0.26
        case .settings: return 0.32
        }
    }

    var darkBackdropInkOpacity: Double {
        switch self {
        case .dashboard: return 0.42
        case .popover: return 0.34
        case .floatingPanel: return 0.30
        case .widget: return 0.32
        case .settings: return 0.38
        }
    }

    var ambientGradientOpacity: Double {
        switch self {
        case .dashboard, .settings: return 0.050
        case .popover: return 0.045
        case .floatingPanel: return 0.040
        case .widget: return 0.050
        }
    }

    var accentGlowOpacity: Double {
        switch self {
        case .dashboard, .settings: return 0.055
        case .popover: return 0.050
        case .floatingPanel: return 0.045
        case .widget: return 0.050
        }
    }

    var panelDarkeningScale: Double {
        switch self {
        case .dashboard: return 0.82
        case .popover: return 0.72
        case .floatingPanel: return 0.64
        case .widget: return 0.70
        case .settings: return 0.78
        }
    }

    var shadowScale: Double {
        switch self {
        case .dashboard: return 0.68
        case .popover: return 0.52
        case .floatingPanel: return 0.50
        case .widget: return 0.44
        case .settings: return 0.58
        }
    }

    var borderScale: Double {
        switch self {
        case .dashboard: return 0.76
        case .popover: return 0.88
        case .floatingPanel: return 0.92
        case .widget: return 0.78
        case .settings: return 0.82
        }
    }
}

public enum ProGlassTheme {
    public static let accent = Color(hex: "#0A84FF")
    public static let panelAccent = Color(hex: "#5B8AF5")
    public static let ink = Color(hex: "#05070D")
    public static let charcoal = Color(hex: "#0A0D14")
    public static let elevatedCharcoal = Color(hex: "#111520")
    public static let hairline = Color.white.opacity(0.105)
}



// MARK: - Liquid Glass Card Background Modifier





#if os(macOS)
#endif
