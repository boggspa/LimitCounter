import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Color + Date Helpers

public func usageColor(for fraction: Double, accentColor: Color) -> Color {
    switch fraction {
    case ..<0.6:
        return accentColor
    case ..<0.9:
        return Color(hex: "#F59E0B")
    default:
        return Color(hex: "#DC2626")
    }
}

func progressiveMeterGradient(fraction: Double, accentColor: Color) -> LinearGradient {
    let orange = Color(hex: "#F59E0B")
    let red = Color(hex: "#DC2626")
    let clampedFraction = min(max(fraction, 0), 1)

    guard clampedFraction > 0.6 else {
        return LinearGradient(
            colors: [accentColor.opacity(0.98), accentColor],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    let orangeStart = min(1, 0.6 / clampedFraction)

    guard clampedFraction > 0.9 else {
        return LinearGradient(
            stops: [
                .init(color: accentColor.opacity(0.98), location: 0.0),
                .init(color: accentColor, location: orangeStart),
                .init(color: orange, location: 1.0)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    let redStart = min(1, 0.9 / clampedFraction)

    return LinearGradient(
        stops: [
            .init(color: accentColor.opacity(0.98), location: 0.0),
            .init(color: accentColor, location: orangeStart),
            .init(color: orange, location: redStart),
            .init(color: red, location: 1.0)
        ],
        startPoint: .leading,
        endPoint: .trailing
    )
}

extension Color {
    public init(hex: String) {
        let hex = hex.trimmingCharacters(in: .init(charactersIn: "#"))
        let val = UInt64(hex, radix: 16) ?? 0
        let r = Double((val >> 16) & 0xFF) / 255
        let g = Double((val >> 8) & 0xFF) / 255
        let b = Double(val & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}

