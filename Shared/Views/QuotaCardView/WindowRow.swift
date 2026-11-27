import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Window Row

public struct QuotaWindowRow: View {
    let window: QuotaWindow
    let accentColor: Color
    let providerID: ProviderID?

    public init(window: QuotaWindow, accentColor: Color, providerID: ProviderID? = nil) {
        self.window = window
        self.accentColor = accentColor
        self.providerID = providerID
    }

    public var body: some View {
        let pace = window.pace(providerID: providerID)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(window.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text(window.leadingValueText(for: providerID))
                    .font(.headline.weight(.bold))
                    .foregroundStyle(usageColor(for: window.fractionUsed, accentColor: accentColor))
            }

            if window.hasExplicitLimit {
                QuotaProgressBar(
                    fraction: window.fractionUsed,
                    accentColor: accentColor,
                    pace: pace,
                    segmentCount: window.segmentCount(for: providerID)
                )
            }

            HStack {
                Text(window.measurementSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if let pace, pace.shouldSurface {
                    PaceBadge(pace: pace)
                }
                if let resetDate = window.resetDate {
                    Text("Resets \(resetDate.countdownString)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

        }
    }
}

private struct PaceBadge: View {
    let pace: QuotaPace

    private var color: Color {
        Color(hex: pace.colorHex)
    }

    var body: some View {
        Text(pace.compactStatusText)
            .font(.caption2.weight(.bold))
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.12), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(color.opacity(0.18), lineWidth: 0.5)
            )
    }
}

struct SnapshotSignalNotice: View {
    let signal: QuotaSignal
    let accentColor: Color

    private var signalColor: Color {
        switch signal.severity {
        case .info:
            return accentColor
        case .warning:
            return .yellow
        case .critical:
            return .red
        }
    }

    private var iconName: String {
        if let resetKind = signal.resetKind {
            return resetKind.systemImageName
        }
        switch signal.kind {
        case .unexpectedRecovery:
            return "sparkles.rectangle.stack"
        case .scheduledReset:
            return "arrow.clockwise.circle"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(signalColor)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(signalColor.opacity(0.14))
                )

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(signal.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 8)

                    Text(signal.detectedAt.relativeString)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Text(signal.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let confidenceText = signal.confidenceText {
                    Text(confidenceText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.065), lineWidth: 1)
        )
    }
}

