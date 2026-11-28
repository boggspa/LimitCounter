import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - DashboardView (extension)

#if os(iOS)
extension DashboardView {
    func shouldUseIPadDashboard(size: CGSize) -> Bool {
        UIDevice.current.userInterfaceIdiom == .pad && size.width >= 860 && size.height >= 560
    }
    func iPadDashboardShell(size: CGSize) -> some View {
        let rightColumnWidth = min(max(size.width * 0.34, 360), 470)

        return VStack(spacing: 0) {
            iPadDashboardHeader
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

            HStack(alignment: .top, spacing: 14) {
                iPadUsageColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                iPadInsightColumn
                    .frame(width: rightColumnWidth)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .background(iPadWorkspaceBackground)
    }
    var iPadDashboardHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Dashboard")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                Text(lastSyncText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 16)

            iPadStatusTiles

            sharedControlPill
        }
    }
    var iPadStatusTiles: some View {
        HStack(spacing: 8) {
            iPadStatusTile(title: "Meters", value: "\(usageMeterCards.count)", accent: ProGlassTheme.accent)
            iPadStatusTile(title: "Signals", value: "\(appState.syncErrors.count)", accent: appState.syncErrors.isEmpty ? ProGlassTheme.panelAccent : .red)
        }
    }
    func iPadStatusTile(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 8, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.18), lineWidth: 1)
        )
    }
    var iPadUsageColumn: some View {
        GlassCardContainer(style: .bare, accent: ProGlassTheme.accent, cornerRadius: 22) {
            VStack(alignment: .leading, spacing: 10) {
                iPadColumnHeader(
                    title: "Meters",
                    subtitle: "\(usageMeterCards.count) active cards",
                    systemImage: "gauge.with.dots.needle.50percent",
                    accent: ProGlassTheme.accent
                )
                .padding(.horizontal, 2)

                ScrollView {
                    LazyVStack(spacing: 12) {
                        if usageMeterCards.isEmpty {
                            GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
                                emptyDashboardState
                            }
                        } else {
                            ForEach(usageMeterCards) { item in
                                dashboardCard(item)
                            }
                        }
                    }
                    .reorderStack(
                        controller: cardReorder,
                        order: usageMeterCards.map(\.id),
                        accent: cardAccent,
                        onMove: { key, gap in moveCard(key, toGap: gap, among: usageMeterCards) },
                        phantom: cardPhantom
                    )
                    .padding(.bottom, 8)
                }
                .reorderAutoscroll(reorderAutoscroller)
            }
        }
    }
    var iPadInsightColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            iPadColumnHeader(
                title: "Telemetry",
                subtitle: "\(iPadInsightSnapshots.count) sources",
                systemImage: "waveform.path.ecg.rectangle",
                accent: ProGlassTheme.panelAccent
            )

            ScrollView {
                VStack(spacing: 12) {
                    ModelUsageSummaryCard { navigationPath.append(DashboardRoute.modelUsage) }
                    LLMActivityHeatmapView(snapshots: appState.snapshots, modelUsage: appState.modelUsage)
                        .frame(height: 232)

                    ForEach(iPadInsightSnapshots) { snapshot in
                        iPadInsightCard(snapshot)
                    }

                    if iPadInsightSnapshots.isEmpty {
                        GlassCardContainer(style: .panel, accent: ProGlassTheme.panelAccent, cornerRadius: 16) {
                            Text("No telemetry yet")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }
    func iPadColumnHeader(title: String, subtitle: String, systemImage: String, accent: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.92))
                Text(subtitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            GlassPanel(
                style: .hud,
                accent: accent,
                shape: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        )
    }
    func iPadInsightCard(_ snapshot: QuotaSnapshot) -> some View {
        let accent = iPadAccent(for: snapshot)
        let metricItems = iPadMetricItems(for: snapshot)
        let balanceItems = iPadBalanceItems(for: snapshot)

        return GlassCardContainer(style: .panel, accent: accent, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    ProviderBrandIconView(providerID: iPadDisplayProvider(for: snapshot), size: 22)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(iPadInsightTitle(for: snapshot))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)

                        Text(snapshot.statsSectionTitle ?? snapshot.balancesSectionTitle ?? "Local telemetry")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Text(snapshot.fetchedAt.relativeString)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if !snapshot.signals.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(snapshot.signals.prefix(2)) { signal in
                            iPadSignalRow(signal, accent: accent)
                        }
                    }
                }

                if !metricItems.isEmpty {
                    SnapshotMetricListView(items: Array(metricItems.prefix(6)), accentColor: accent)
                }

                if !balanceItems.isEmpty {
                    SnapshotMetricListView(items: Array(balanceItems.prefix(3)), accentColor: accent)
                }
            }
        }
    }
    func iPadSignalRow(_ signal: QuotaSignal, accent: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: 20, height: 20)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(signal.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(signal.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    var usageMeterCards: [DashboardCardItem] {
        dashboardCards.filter { item in
            if case .heatmap = item { return false }
            return true
        }
    }
    var iPadInsightSnapshots: [QuotaSnapshot] {
        appState.snapshots
            .filter { snapshot in
                snapshot.fetchState == .success
                    && (snapshot.providerID == .codexTelemetry || visibilityStore.isVisible(snapshot.providerID))
                    && (!snapshot.stats.isEmpty || !snapshot.balances.isEmpty || !snapshot.signals.isEmpty)
            }
            .sorted {
                iPadInsightRank(for: $0.providerID) < iPadInsightRank(for: $1.providerID)
            }
    }
    func iPadInsightRank(for providerID: ProviderID) -> Int {
        if providerID == .codexTelemetry { return ProviderCardOrderStore.nonisolatedRank(for: .openai) - 1 }
        return ProviderCardOrderStore.nonisolatedRank(for: providerID)
    }
    func iPadDisplayProvider(for snapshot: QuotaSnapshot) -> ProviderID {
        snapshot.providerID == .codexTelemetry ? .openai : snapshot.providerID
    }
    func iPadAccent(for snapshot: QuotaSnapshot) -> Color {
        Color(hex: iPadDisplayProvider(for: snapshot).accentColorHex)
    }
    func iPadInsightTitle(for snapshot: QuotaSnapshot) -> String {
        snapshot.providerID == .codexTelemetry ? "Codex Telemetry" : snapshot.displayName
    }
    func iPadMetricItems(for snapshot: QuotaSnapshot) -> [SnapshotMetricItem] {
        snapshot.stats.map {
            SnapshotMetricItem(id: $0.id, title: $0.label, value: $0.valueText, subtitle: $0.subtitle)
        }
    }
    func iPadBalanceItems(for snapshot: QuotaSnapshot) -> [SnapshotMetricItem] {
        snapshot.balances.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
            )
        }
    }
    var iPadWorkspaceBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: "#070A12").opacity(0.20),
                    Color(hex: "#0B111D").opacity(0.30),
                    Color.black.opacity(0.20)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [
                    ProGlassTheme.accent.opacity(0.05),
                    Color.clear
                ],
                center: UnitPoint(x: 0.58, y: 0.10),
                startRadius: 20,
                endRadius: 620
            )
            .blendMode(.screen)
        }
    }
}
#endif
