import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - stackCaption

let stackCaption = Font.system(size: 9, weight: .semibold, design: .rounded)





/// The meters' 4 pt bar.
struct StackBar: View {
    let fraction: Double
    let color: Color
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule().fill(color.gradient).frame(width: geometry.size.width * min(1, max(0, fraction.isFinite ? fraction : 0)))
            }
        }.frame(height: 4).accessibilityHidden(true)
    }
}

