import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Progress Bar

public struct QuotaProgressBar: View {
    let fraction: Double
    let accentColor: Color
    let pace: QuotaPace?
    let segmentCount: Int?
    var height: CGFloat = 8

    public init(fraction: Double, accentColor: Color, height: CGFloat = 8, pace: QuotaPace? = nil, segmentCount: Int? = nil) {
        self.fraction = fraction
        self.accentColor = accentColor
        self.height = height
        self.pace = pace
        self.segmentCount = segmentCount
    }

    public var body: some View {
        GeometryReader { geo in
            let clampedFraction = min(max(fraction, 0), 1)
            let fillColor = usageColor(for: clampedFraction, accentColor: accentColor)
            let fillWidth = geo.size.width * clampedFraction
            let markerWidth = max(2, height * 0.28)

            ZStack(alignment: .leading) {
                // Glass tube track
                RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                    .fill(Color.white.opacity(0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.22),
                                        Color.white.opacity(0.05)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.5
                            )
                    )
                    .frame(height: height)

                if clampedFraction > 0 {
                    // Liquid fill with specular glass highlight
                    RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                        .fill(progressiveMeterGradient(fraction: clampedFraction, accentColor: accentColor))
                        .frame(width: fillWidth, height: height)
                        .shadow(color: fillColor.opacity(0.5), radius: 5, y: 0)
                        .overlay(alignment: .top) {
                            // Specular highlight — top ~45% of fill appears as glass refraction
                            RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(0.58),
                                            Color.white.opacity(0.0)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .frame(width: fillWidth, height: height * 0.46)
                        }
                }

                if let count = segmentCount, count > 1 {
                    ForEach(1..<count, id: \.self) { i in
                        let divisionFraction = Double(i) / Double(count)
                        let markerX = geo.size.width * divisionFraction
                        
                        Rectangle()
                            .fill(Color.white.opacity(0.5))
                            .frame(width: 1.5, height: height)
                            .offset(x: markerX - 0.75)
                    }
                }

                if let pace, pace.shouldSurface {
                    let markerX = min(
                        max((geo.size.width * pace.expectedFraction) - (markerWidth / 2), 0),
                        max(geo.size.width - markerWidth, 0)
                    )
                    Capsule(style: .continuous)
                        .fill(Color(hex: pace.colorHex).opacity(0.95))
                        .frame(width: markerWidth, height: height + 4)
                        .offset(x: markerX)
                        .shadow(color: Color(hex: pace.colorHex).opacity(0.55), radius: 3, y: 0)
                        .accessibilityLabel("Quota pace guide")
                }
            }
        }
        .frame(height: height)
    }
}

