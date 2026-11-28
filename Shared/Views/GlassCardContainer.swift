import SwiftUI
#if os(macOS)
import AppKit
#endif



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

