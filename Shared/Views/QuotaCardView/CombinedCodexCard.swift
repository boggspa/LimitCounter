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

struct RefreshHaloOverlay: View {
    let accentColor: Color
    let cornerRadius: CGFloat
    @State private var isAnimating = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(
                AngularGradient(
                    gradient: Gradient(colors: [
                        .clear,
                        accentColor.opacity(0.10),
                        accentColor.opacity(0.88),
                        .white.opacity(0.45),
                        accentColor.opacity(0.18),
                        .clear
                    ]),
                    center: .center,
                    angle: .degrees(360)
                ),
                lineWidth: 2
            )
            .blur(radius: 1.2)
            .blendMode(.screen)
            .shadow(color: accentColor.opacity(0.24), radius: 18, x: 0, y: 0)
            .opacity(isAnimating ? 0 : 1)
            .onAppear {
                withAnimation(.linear(duration: 2.0)) {
                    isAnimating = true
                }
            }
            .allowsHitTesting(false)
    }
}

/// The detailed balance section includes a clear unavailable state for
/// providers whose quota source does not always carry purchased credits.
struct SnapshotBalanceListView: View {
    let snapshot: QuotaSnapshot
    let accentColor: Color

    var body: some View {
        SnapshotMetricListView(items: items, accentColor: accentColor)
    }

    private var items: [SnapshotMetricItem] {
        let balances = snapshot.balances.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
            )
        }
        // The admin-key API bill is a separate pool from the account's own
        // balances, so it closes the list under its own name.
        let apiUsage = snapshot.apiUsage.map { report in
            [SnapshotMetricItem(
                id: report.id,
                title: report.label,
                value: report.balance?.valueText ?? "—",
                subtitle: report.balance?.subtitle ?? report.failureMessage
            )]
        } ?? []
        guard let credits = snapshot.usageCredits, credits.balance == nil else { return balances + apiUsage }
        return [SnapshotMetricItem(title: "Usage Credits", value: credits.valueText, subtitle: credits.detail)] + balances + apiUsage
    }
}

public struct SnapshotMetricItem: Identifiable, Hashable {
    public let id: UUID
    public let title: String
    public let value: String
    public let subtitle: String?

    public init(
        id: UUID = UUID(),
        title: String,
        value: String,
        subtitle: String? = nil
    ) {
        self.id = id
        self.title = title
        self.value = value
        self.subtitle = subtitle
    }
}

public struct SnapshotMetricListView: View {
    let items: [SnapshotMetricItem]
    let accentColor: Color

    public init(items: [SnapshotMetricItem], accentColor: Color) {
        self.items = items
        self.accentColor = accentColor
    }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                SnapshotMetricRow(item: item, accentColor: accentColor)

                if index < items.count - 1 {
                    Divider()
                        .overlay(Color.white.opacity(0.06))
                }
            }
        }
        .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.065), lineWidth: 1)
        )
    }
}

public struct SnapshotMetricRow: View {
    let item: SnapshotMetricItem
    let accentColor: Color

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)

                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)

            Text(item.value)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accentColor)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

