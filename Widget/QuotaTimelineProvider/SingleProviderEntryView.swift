import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Single Provider Entry View

public struct SingleProviderWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaWidgetEntry

    public init(entry: QuotaWidgetEntry) {
        self.entry = entry
    }

    public var body: some View {
        Group {
            if let first = entry.snapshots.first(where: { $0.providerID != .codexTelemetry }) {
                switch family {
                case .systemMedium:
                    QuotaCardSmallView(snapshot: first, style: .bare)
                        .padding(10)
                case .systemLarge:
                    LargeSingleProviderView(
                        snapshot: first,
                        telemetrySnapshot: QuotaTimelineProvider.telemetrySnapshot(for: first, from: entry.allSnapshots),
                        style: .bare
                    )
                    .padding(10)
                default:
                    QuotaCardSmallView(snapshot: first, style: .bare)
                        .padding(10)
                }
            } else if let first = entry.snapshots.first {
                // If only telemetry is available for some reason
                QuotaCardSmallView(snapshot: first, style: .bare)
                    .padding(10)
            } else {
                emptyState
            }
        }
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
        .preferredColorScheme(.dark)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "chart.bar.fill")
                .font(.title2)
                .foregroundStyle(.white)
            Text("Open app to configure")
                .font(.caption)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Large single provider view with bigger text
public struct LargeSingleProviderView: View {
    let snapshot: QuotaSnapshot
    var telemetrySnapshot: QuotaSnapshot? = nil
    var style: AppChromeStyle = .panel

    private var accent: Color { Color(hex: snapshot.providerID.accentColorHex) }
    private var windows: [QuotaWindow] { snapshot.compactSummaryWindows }

    public var body: some View {
        GlassCardContainer(style: style, accent: accent, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProviderBrandIconView(providerID: snapshot.providerID, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        ProviderCardTitleText(title: snapshot.accountDisplayName, accentColor: accent)
                        Text("Updated \(snapshot.fetchedAt.relativeString)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                    }
                    Spacer()
                    if let plan = snapshot.planName {
                        Text(plan)
                             .font(.caption.weight(.bold))
                             .foregroundStyle(accent)
                     }
                }

                if !windows.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(windows) { window in
                            largeWindowView(window)
                        }
                    }
                } else {
                    Text("No usage data available")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                }

                if let telemetrySnapshot, !telemetrySnapshot.stats.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(telemetrySnapshot.statsSectionTitle ?? "Telemetry")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)

                        VStack(spacing: 4) {
                            ForEach(telemetrySnapshot.stats.prefix(2)) { stat in
                                HStack {
                                    Text(stat.label)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(stat.valueText)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(accent)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                    }
                    .padding(.top, 4)
                }

                Spacer(minLength: 0)
            }
            .padding(6)
        }
    }

    private func largeWindowView(_ window: QuotaWindow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: 6)

                if let resetText = compactResetText(for: window) {
                    Text(resetText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Text(window.leadingValueText)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(usageColor(for: window.fractionUsed, accentColor: accent))
                    .lineLimit(1)
                    .monospacedDigit()
            }

            if window.hasExplicitLimit {
                QuotaProgressBar(
                    fraction: window.fractionUsed,
                    accentColor: accent,
                    height: 8,
                    pace: window.pace(providerID: snapshot.providerID),
                    segmentCount: window.segmentCount(for: snapshot.providerID)
                )
            }

            Text(window.measurementSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func compactResetText(for window: QuotaWindow) -> String? {
        guard let resetDate = window.resetDate else { return nil }
        let text = resetDate.countdownString
        return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
    }
}

