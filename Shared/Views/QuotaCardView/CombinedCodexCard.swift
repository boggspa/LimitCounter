import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Combined Codex Card

public struct CodexOverviewCardView: View {
    let usageSnapshot: QuotaSnapshot
    let telemetrySnapshot: QuotaSnapshot?
    let isRefreshing: Bool
    @StateObject private var disclosureStore = ProviderCardDisclosureStore.shared

    public init(usageSnapshot: QuotaSnapshot, telemetrySnapshot: QuotaSnapshot?) {
        self.init(usageSnapshot: usageSnapshot, telemetrySnapshot: telemetrySnapshot, isRefreshing: false)
    }

    public init(usageSnapshot: QuotaSnapshot, telemetrySnapshot: QuotaSnapshot?, isRefreshing: Bool) {
        self.usageSnapshot = usageSnapshot
        self.telemetrySnapshot = telemetrySnapshot
        self.isRefreshing = isRefreshing
    }

    private var accentColor: Color {
        Color(hex: usageSnapshot.providerID.accentColorHex)
    }

    private var telemetryRows: [QuotaStat] {
        telemetrySnapshot?.stats ?? []
    }

    private var telemetrySignals: [QuotaSignal] {
        telemetrySnapshot?.signals ?? []
    }

    private var telemetryBalances: [QuotaBalance] {
        telemetrySnapshot?.balances ?? []
    }

    private var usageBalances: [QuotaBalance] {
        usageSnapshot.balances
    }

    private var telemetryAccentColor: Color { accentColor }

    private var showsTelemetryDetails: Bool {
        disclosureStore.isExpanded(for: usageSnapshot.providerID)
    }

    private var latestUpdatedAt: Date {
        max(usageSnapshot.fetchedAt, telemetrySnapshot?.fetchedAt ?? usageSnapshot.fetchedAt)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            combinedHeader
            Divider().overlay(Color.white.opacity(0.10))
            combinedBody
        }
        .overlay(alignment: .topTrailing) {
            if hasTelemetryContent {
                telemetryToggleButton
                    .padding(.top, 8)
                    .padding(.trailing, 8)
            }
        }
        .glassCardBackground(accent: accentColor, cornerRadius: 16)
        .overlay {
            if isRefreshing {
                RefreshHaloOverlay(accentColor: accentColor, cornerRadius: 16)
            }
        }
    }

    private var combinedHeader: some View {
        HStack(spacing: 8) {
            ProviderBrandIconView(providerID: usageSnapshot.providerID, size: 24)

            VStack(alignment: .leading, spacing: 1) {
                ProviderCardTitleText(title: usageSnapshot.displayName, accentColor: accentColor)

                headerMetadataLine(plan: usageSnapshot.planName, updatedAt: latestUpdatedAt)
            }

            Spacer()

            fetchStateIndicator
        }
        .padding(10)
    }

    @ViewBuilder
    private var fetchStateIndicator: some View {
        switch usageSnapshot.fetchState {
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

    private var combinedBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !usageSnapshot.summaryWindows.isEmpty {
                VStack(spacing: 8) {
                    ForEach(usageSnapshot.summaryWindows) { window in
                        QuotaWindowRow(window: window, accentColor: accentColor, providerID: usageSnapshot.providerID)
                    }
                }
            }

            if showsTelemetryDetails {
                if !usageBalances.isEmpty {
                    supplementalSection(title: usageSnapshot.balancesSectionTitle ?? "Credits / Balance") {
                        SnapshotMetricListView(
                            items: usageBalances.map {
                                SnapshotMetricItem(
                                    id: $0.id,
                                    title: $0.label,
                                    value: $0.valueText,
                                    subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
                                )
                            },
                            accentColor: telemetryAccentColor
                        )
                    }
                }

                if !telemetrySignals.isEmpty {
                    supplementalSection(title: "Recent Changes") {
                        VStack(spacing: 6) {
                            ForEach(telemetrySignals.prefix(2)) { signal in
                                SnapshotSignalNotice(signal: signal, accentColor: telemetryAccentColor)
                            }
                        }
                    }
                }

                if let telemetrySnapshot, !telemetryRows.isEmpty {
                    supplementalSection(title: telemetrySnapshot.statsSectionTitle ?? "Telemetry") {
                        SnapshotMetricListView(
                            items: telemetryRows.map {
                                SnapshotMetricItem(
                                    id: $0.id,
                                    title: $0.label,
                                    value: $0.valueText,
                                    subtitle: $0.subtitle
                                )
                            },
                            accentColor: telemetryAccentColor
                        )
                    }
                }

                if let telemetrySnapshot, !telemetryBalances.isEmpty {
                    supplementalSection(title: telemetrySnapshot.balancesSectionTitle ?? "Telemetry Balance") {
                        SnapshotMetricListView(
                            items: telemetryBalances.map {
                                SnapshotMetricItem(
                                    id: $0.id,
                                    title: $0.label,
                                    value: $0.valueText,
                                    subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
                                )
                            },
                            accentColor: telemetryAccentColor
                        )
                    }
                }
            }
        }
        .padding(10)
    }

    private var hasTelemetryContent: Bool {
        telemetrySnapshot?.hasContent == true || !usageSnapshot.balances.isEmpty
    }

    private var telemetryToggleButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                disclosureStore.toggle(usageSnapshot.providerID)
            }
        } label: {
            Image(systemName: "tablecells.fill.badge.ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(showsTelemetryDetails ? telemetryAccentColor : .white)
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(telemetryAccentColor.opacity(0.28), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsTelemetryDetails ? "Hide telemetry details" : "Show telemetry details")
    }
}






