import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Card (full app size)

extension QuotaCardView {

    var cardHeader: some View {
        HStack(spacing: 8) {
            ProviderBrandIconView(providerID: snapshot.providerID, size: 24)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    ProviderCardTitleText(title: snapshot.displayName, accentColor: accentColor)
                    if let badge = snapshot.accountBadgeText {
                        AccountLabelChip(text: badge, accent: accentColor)
                    }
                }

                headerMetadataLine(plan: snapshot.planName, updatedAt: snapshot.fetchedAt)

                if let banked = snapshot.resetCredits, banked.hasAvailableReset {
                    BankedResetPill(text: banked.statusLine() ?? "Reset banked", accent: accentColor, compact: false)
                        .padding(.top, 3)
                }
            }

            Spacer()

            fetchStateIndicator
        }
        .padding(10)
        .background(
            LinearGradient(
                colors: [
                    accentColor.opacity(0.13),
                    accentColor.opacity(0.0)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
    }
    @ViewBuilder
    var fetchStateIndicator: some View {
        switch snapshot.fetchState {
        case .success:
            EmptyView()
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.system(size: 16))
        case .notConfigured:
            Image(systemName: "gear")
                .foregroundStyle(.secondary)
                .font(.system(size: 16))
        }
    }

    // MARK: - Body
    @ViewBuilder
    var cardBody: some View {
        switch snapshot.fetchState {
        case .success:
            if !snapshot.hasContent {
                VStack(alignment: .leading, spacing: 10) {
                    Text("No usage data available")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if showsTelemetryDetails, let title = snapshot.balancesSectionTitle {
                        supplementalSection(title: title) {
                            SnapshotBalanceListView(snapshot: snapshot, accentColor: accentColor)
                        }
                    }
                }
                .padding(8)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if showsTelemetryDetails, !snapshot.signals.isEmpty {
                        supplementalSection(title: "Recent Changes") {
                            VStack(spacing: 6) {
                                ForEach(snapshot.signals.prefix(2)) { signal in
                                    SnapshotSignalNotice(signal: signal, accentColor: accentColor)
                                }
                            }
                        }
                    }

                    let windows = snapshot.summaryWindows
                    if !windows.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(windows) { window in
                                QuotaWindowRow(window: window, accentColor: accentColor, providerID: snapshot.providerID)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(accentColor.opacity(0.06))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .strokeBorder(
                                                        LinearGradient(
                                                            colors: [
                                                                Color.white.opacity(0.13),
                                                                Color.white.opacity(0.03)
                                                            ],
                                                            startPoint: .topLeading,
                                                            endPoint: .bottomTrailing
                                                        ),
                                                        lineWidth: 0.5
                                                    )
                                            )
                                    )
                            }
                        }
                    }

                    if showsTelemetryDetails, snapshot.providerID != .kimi,
                       let statsTitle = snapshot.statsSectionTitle {
                        supplementalSection(title: statsTitle) {
                            SnapshotMetricListView(
                                items: snapshot.stats.map {
                                    SnapshotMetricItem(
                                        id: $0.id,
                                        title: $0.label,
                                        value: $0.valueText,
                                        subtitle: $0.subtitle
                                    )
                                },
                                accentColor: accentColor
                            )
                        }
                    }

                    if showsTelemetryDetails, snapshot.providerID != .kimi,
                       let balancesTitle = snapshot.balancesSectionTitle {
                        supplementalSection(title: balancesTitle) {
                            SnapshotBalanceListView(snapshot: snapshot, accentColor: accentColor)
                        }
                    }
                }
                .padding(10)
            }

        case .error:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Text("Update failed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)

        case .notConfigured:
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .foregroundStyle(.secondary)
                Text("Configure a credential you control")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
        }
    }

    // MARK: - Footer
    var hasTelemetryContent: Bool {
        if !snapshot.signals.isEmpty { return true }
        if snapshot.providerID == .kimi { return false }
        return !snapshot.stats.isEmpty || snapshot.balancesSectionTitle != nil
    }
    var telemetryToggleButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                disclosureStore.toggle(snapshot.providerID)
            }
        } label: {
            Image(systemName: "tablecells.fill.badge.ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(showsTelemetryDetails ? accentColor : .white)
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(accentColor.opacity(0.28), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsTelemetryDetails ? "Hide telemetry details" : "Show telemetry details")
    }

    // MARK: - Background
    var cardBackground: some View {
        ZStack {
            Color(hex: "#141420")
            LinearGradient(
                colors: [accentColor.opacity(0.06), .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}
