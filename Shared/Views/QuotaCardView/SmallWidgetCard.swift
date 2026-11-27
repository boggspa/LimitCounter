import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Small Widget Card

/// Compact version for small widget family
public struct QuotaCardSmallView: View {
    let snapshot: QuotaSnapshot
    var style: AppChromeStyle = .panel

    public init(snapshot: QuotaSnapshot, style: AppChromeStyle = .panel) {
        self.snapshot = snapshot
        self.style = style
    }

    private var accent: Color { Color(hex: snapshot.providerID.accentColorHex) }
    private var windows: [QuotaWindow] { snapshot.compactSummaryWindows }

    public var body: some View {
        GlassCardContainer(style: style, accent: accent, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    ProviderBrandIconView(providerID: snapshot.providerID, size: 14)
                    Text(snapshot.accountDisplayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                if !windows.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(windows) { window in
                            compactWindowView(window)
                        }
                    }
                } else {
                    Text("No data")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
        }
    }

    private func compactWindowView(_ window: QuotaWindow) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(window.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Spacer(minLength: 3)

                if let resetText = compactResetText(for: window) {
                    Text(resetText)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }

                Text(window.leadingValueText(for: snapshot.providerID))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(usageColor(for: window.fractionUsed, accentColor: accent))
                    .lineLimit(1)
                    .monospacedDigit()
            }

            if window.hasExplicitLimit {
                QuotaProgressBar(
                    fraction: window.fractionUsed,
                    accentColor: accent,
                    height: 3.5,
                    pace: window.pace(providerID: snapshot.providerID),
                    segmentCount: window.segmentCount(for: snapshot.providerID)
                )
            } else if compactResetText(for: window) == nil {
                Text(window.measurementSummary)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func compactResetText(for window: QuotaWindow) -> String? {
        guard let resetDate = window.resetDate else { return nil }
        let text = resetDate.countdownString
        return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
    }
}

