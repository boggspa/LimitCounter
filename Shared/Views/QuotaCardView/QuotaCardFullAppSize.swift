import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Card (full app size)

public struct QuotaCardView: View {
    let snapshot: QuotaSnapshot
    let isRefreshing: Bool
    @StateObject private var disclosureStore = ProviderCardDisclosureStore.shared

    public init(snapshot: QuotaSnapshot) {
        self.init(snapshot: snapshot, isRefreshing: false)
    }

    public init(snapshot: QuotaSnapshot, isRefreshing: Bool) {
        self.snapshot = snapshot
        self.isRefreshing = isRefreshing
    }

    private var accentColor: Color {
        Color(hex: snapshot.providerID.accentColorHex)
    }

    private var showsTelemetryDetails: Bool {
        disclosureStore.isExpanded(for: snapshot.providerID)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            cardHeader
            Divider().overlay(Color.white.opacity(0.10))
            cardBody
        }
        .overlay(alignment: .topTrailing) {
            if hasTelemetryContent {
                telemetryToggleButton
                    .padding(.top, 8)
                    .padding(.trailing, 8)
            }
        }
        // Apply Liquid Glass via the new container-level modifier
        // instead of `.background(GlassPanel(...))`. The modifier
        // routes `.regularMaterial` + `.glassEffect()` at the correct
        // z-order so card content stays foreground regardless of
        // backing-material density.
        .glassCardBackground(accent: accentColor, cornerRadius: 16)
        .overlay {
            if isRefreshing {
                RefreshHaloOverlay(accentColor: accentColor, cornerRadius: 16)
            }
        }
    }

    // MARK: - Header

    private var cardHeader: some View {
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
    private var fetchStateIndicator: some View {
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
    private var cardBody: some View {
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

    private var hasTelemetryContent: Bool {
        if !snapshot.signals.isEmpty { return true }
        if snapshot.providerID == .kimi { return false }
        return !snapshot.stats.isEmpty || snapshot.balancesSectionTitle != nil
    }

    private var telemetryToggleButton: some View {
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

    private func supplementalSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            content()
        }
    }

    // MARK: - Background

    private var cardBackground: some View {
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

