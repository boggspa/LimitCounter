import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - ResetCelebrationEffect

struct ResetCelebrationEffect: View {
    let accent: Color
    let reduceMotion: Bool
    let isAnimated: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion || !isAnimated)) { timeline in
            let phase = reduceMotion || !isAnimated
                ? 0.0
                : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3) / 3

            ResetCelebrationFrame(
                accent: accent,
                phase: phase,
                reduceMotion: reduceMotion || !isAnimated
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}


// MARK: - ResetCelebrationFrame

struct ResetCelebrationFrame: View {
    let accent: Color
    let phase: Double
    let reduceMotion: Bool

    private let sparkCount = 7

    private var rainbow: AngularGradient {
        AngularGradient(
            colors: [accent, .cyan, .blue, .purple, .pink, .orange, .yellow, .green, accent],
            center: .center,
            angle: .degrees(phase * 360)
        )
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(rainbow, lineWidth: 2)
                    .shadow(color: accent.opacity(0.55), radius: 7)

                ForEach(0..<sparkCount, id: \.self) { index in
                    ResetOrbitingSpark(
                        index: index,
                        count: sparkCount,
                        phase: phase,
                        reduceMotion: reduceMotion,
                        containerSize: proxy.size
                    )
                }
            }
        }
    }
}


// MARK: - ResetOrbitingSpark

struct ResetOrbitingSpark: View {
    let index: Int
    let count: Int
    let phase: Double
    let reduceMotion: Bool
    let containerSize: CGSize

    private var angle: Double {
        (Double(index) / Double(count) + phase) * Double.pi * 2
    }

    private var pulse: Double {
        guard !reduceMotion else { return 0.72 }
        return 0.45 + 0.55 * ((sin(phase * Double.pi * 6 + Double(index)) + 1) / 2)
    }

    private var sparkPosition: CGPoint {
        CGPoint(
            x: containerSize.width / 2 + cos(angle) * max(0, containerSize.width / 2 - 7),
            y: containerSize.height / 2 + sin(angle) * max(0, containerSize.height / 2 - 7)
        )
    }

    var body: some View {
        Image(systemName: index.isMultiple(of: 2) ? "sparkle" : "bolt.fill")
            .font(.system(size: index.isMultiple(of: 2) ? 8 : 6, weight: .bold))
            .foregroundStyle(sparkColor)
            .shadow(color: sparkColor.opacity(0.85), radius: 4)
            .scaleEffect(0.82 + pulse * 0.38)
            .opacity(pulse)
            .position(sparkPosition)
    }

    private var sparkColor: Color {
        switch index % 6 {
        case 0: return .cyan
        case 1: return .blue
        case 2: return .purple
        case 3: return .pink
        case 4: return .orange
        default: return .green
        }
    }
}


#if os(macOS)
// MARK: - SidebarUtilityRow

struct SidebarUtilityRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let accent: Color
    let isActive: Bool
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(action: action) {
                    rowContent
                }
                .buttonStyle(.plain)
            } else {
                rowContent
            }
        }
    }

    private var rowContent: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(isActive ? accent : .secondary)
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(isActive ? 0.075 : 0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isActive ? .white : .secondary)
                Text(subtitle)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isActive ? accent.opacity(0.105) : Color.white.opacity(0.028))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isActive ? accent.opacity(0.20) : Color.white.opacity(0.055), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}
#endif
