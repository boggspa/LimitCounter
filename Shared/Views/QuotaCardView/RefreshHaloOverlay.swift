import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - RefreshHaloOverlay

struct RefreshHaloOverlay: View {
    let accentColor: Color
    let cornerRadius: CGFloat
    @State private var isAnimating = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(
                AngularGradient(
                    gradient: Gradient(colors: [
                        .clear,
                        accentColor.opacity(0.10),
                        accentColor.opacity(0.88),
                        .white.opacity(0.45),
                        accentColor.opacity(0.18),
                        .clear
                    ]),
                    center: .center,
                    angle: .degrees(360)
                ),
                lineWidth: 2
            )
            .blur(radius: 1.2)
            .blendMode(.screen)
            .shadow(color: accentColor.opacity(0.24), radius: 18, x: 0, y: 0)
            .opacity(isAnimating ? 0 : 1)
            .onAppear {
                withAnimation(.linear(duration: 2.0)) {
                    isAnimating = true
                }
            }
            .allowsHitTesting(false)
    }
}

