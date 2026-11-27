import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Support
struct WidgetLiquidGlassBackground: View {
    var body: some View {
        #if os(macOS)
        LiquidGlassBackdrop(style: .darkGlass, intensity: .widget)
        #else
        LiquidGlassBackdrop(intensity: .widget)
        #endif
    }
}

