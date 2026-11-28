import SwiftUI


// MARK: - Color

extension Color {
    func lerp(to color: Color, amount: CGFloat) -> Color {
        #if os(macOS)
        let c1 = NSColor(self).usingColorSpace(.deviceRGB) ?? .white
        let c2 = NSColor(color).usingColorSpace(.deviceRGB) ?? .white

        return Color(nsColor: NSColor(
            red: c1.redComponent + (c2.redComponent - c1.redComponent) * amount,
            green: c1.greenComponent + (c2.greenComponent - c1.greenComponent) * amount,
            blue: c1.blueComponent + (c2.blueComponent - c1.blueComponent) * amount,
            alpha: c1.alphaComponent + (c2.alphaComponent - c1.alphaComponent) * amount
        ))
        #else
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0

        UIColor(self).getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        UIColor(color).getRed(&r2, green: &g2, blue: &b2, alpha: &a2)

        return Color(uiColor: UIColor(
            red: r1 + (r2 - r1) * amount,
            green: g1 + (g2 - g1) * amount,
            blue: b1 + (b2 - b1) * amount,
            alpha: a1 + (a2 - a1) * amount
        ))
        #endif
    }
}

