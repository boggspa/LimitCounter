import SwiftUI
import AppKit

#if os(macOS)

// MARK: - MenuBarPopoverView

struct MenuBarPopoverView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var appState: AppStateStore
    @StateObject private var panelStore = PinnedPanelStore.shared
    @State private var selectedProviderID: ProviderID?

    private var visibleSnapshots: [QuotaSnapshot] {
        appState.visibleSnapshots
            .filter { $0.providerID.isUserFacingInProviderLists && $0.hasContent }
            .sorted {
                ProviderCardOrderStore.nonisolatedRank(for: $0.providerID) < ProviderCardOrderStore.nonisolatedRank(for: $1.providerID)
            }
    }

    /// One chip per provider, however many accounts it has.
    private var visibleProviderIDs: [ProviderID] {
        var seen = Set<ProviderID>()
        return visibleSnapshots.compactMap { seen.insert($0.providerID).inserted ? $0.providerID : nil }
    }

    /// Every account of the selected provider, primary first.
    private var selectedSnapshots: [QuotaSnapshot] {
        let providerID = selectedProviderID.flatMap { visibleProviderIDs.contains($0) ? $0 : nil }
            ?? visibleProviderIDs.first
        guard let providerID else { return [] }
        return visibleSnapshots.filter { $0.providerID == providerID }
    }

    private var selectedSnapshot: QuotaSnapshot? {
        selectedSnapshots.first
    }

    var body: some View {
        ZStack {
            LiquidGlassBackdrop(style: .liquidGlass, intensity: .popover)

            VStack(spacing: 12) {
                header
                providerSwitcher

                ScrollView {
                    VStack(spacing: 12) {
                        overviewSection
                        ModelUsageSummaryCard {
                            appState.pendingModelUsageNavigation = true
                            openWindow(id: "dashboard")
                            NSApplication.shared.activate(ignoringOtherApps: true)
                        }

                        if selectedSnapshots.isEmpty {
                            emptyState
                        } else {
                            ForEach(selectedSnapshots) { snapshot in
                                focusedProviderSection(snapshot)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }

                footerActions
            }
            .padding(.top, 12)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            selectedProviderID = selectedSnapshot?.providerID
            FloatingPanelManager.shared.reconcile()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(ProGlassTheme.accent)
                .frame(width: 30, height: 30)
                .background(ProGlassTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text("Limit Counter")
                    .font(.system(size: 15, weight: .bold))
                Text(appState.isSyncing ? "Refreshing" : lastUpdatedText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                panelStore.toggle(kind: .overview)
                FloatingPanelManager.shared.reconcile()
            } label: {
                Image(systemName: panelStore.isVisible(kind: .overview) ? "pin.fill" : "pin")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
            }
            .glassButtonStyle()
            .help("Pin overview panel")
        }
        .padding(.horizontal, 12)
    }

    private var providerSwitcher: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(visibleProviderIDs, id: \.self) { providerID in
                    let isSelected = selectedSnapshot?.providerID == providerID
                    Button {
                        selectedProviderID = providerID
                    } label: {
                        HStack(spacing: 5) {
                            ProviderBrandIconView(providerID: providerID, size: 15)
                            Text(providerID.displayName)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .background(
                            Capsule(style: .continuous)
                                .fill((isSelected ? Color(hex: providerID.accentColorHex) : Color.white).opacity(isSelected ? 0.22 : 0.055))
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Color.white.opacity(isSelected ? 0.16 : 0.07), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 32)
    }

    private var overviewSection: some View {
        GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 18, intensity: .popover) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Overview")
                        .font(.caption.weight(.bold))
                    Spacer()
                    Text("\(visibleProviderIDs.count) providers")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 6) {
                    ForEach(visibleSnapshots.prefix(5)) { snapshot in
                        MenuBarOverviewRow(snapshot: snapshot)
                    }
                }
            }
        }
    }

    private func focusedProviderSection(_ snapshot: QuotaSnapshot) -> some View {
        let accent = Color(hex: snapshot.providerID.accentColorHex)

        return GlassCardContainer(style: .panel, accent: accent, cornerRadius: 18, intensity: .popover) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ProviderBrandIconView(providerID: snapshot.providerID, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(snapshot.accountDisplayName)
                            .font(.caption.weight(.bold))
                        MiniMetadataLine(plan: snapshot.displayPlanName, updatedAt: snapshot.fetchedAt)
                    }

                    Spacer()

                    // Pinned panels are per provider, so the pin lives on the
                    // primary account's section.
                    if snapshot.isPrimaryAccount {
                        Button {
                            panelStore.toggle(kind: .provider, providerID: snapshot.providerID)
                            FloatingPanelManager.shared.reconcile()
                        } label: {
                            Image(systemName: panelStore.isVisible(kind: .provider, providerID: snapshot.providerID) ? "pin.fill" : "pin")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 28, height: 28)
                        }
                        .glassButtonStyle()
                        .help("Pin provider panel")
                    }
                }

                if snapshot.fetchState == .error {
                    MiniStatusRow(title: "Update failed", systemImage: "exclamationmark.triangle.fill", color: .red)
                } else if snapshot.summaryWindows.isEmpty && snapshot.analyticsBuckets.isEmpty {
                    MiniStatusRow(title: "No usage windows", systemImage: "chart.bar", color: .secondary)
                } else {
                    VStack(spacing: 7) {
                        ForEach(snapshot.compactSummaryWindows) { window in
                            MiniQuotaWindowRow(window: window, providerID: snapshot.providerID, accent: accent)
                        }

                        if !snapshot.analyticsBuckets.isEmpty {
                            MiniUsageIntelligenceView(providerID: snapshot.providerID, buckets: snapshot.analyticsBuckets, accent: accent)
                        }
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 18, intensity: .popover) {
            MiniStatusRow(title: "No usage data available", systemImage: "chart.bar", color: .secondary)
                .padding(.vertical, 18)
        }
    }

    private var footerActions: some View {
        HStack(spacing: 8) {
            Button {
                Task { await appState.refresh(userInitiated: true) }
            } label: {
                Label("Refresh", systemImage: appState.isSyncing ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
            }
            .glassButtonStyle()

            Button {
                ProviderSetupPresenter.shared.present()
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .glassButtonStyle()

            Button {
                appState.isHeadlessMode.toggle()
            } label: {
                Image(systemName: appState.isHeadlessMode ? "eye.slash.fill" : "eye.fill")
                    .frame(width: 28, height: 28)
            }
            .glassButtonStyle()
            .help("Toggle headless mode")
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private var lastUpdatedText: String {
        guard let lastSyncDate = appState.lastSyncDate else { return "Waiting for first refresh" }
        return "Updated \(lastSyncDate.relativeString)"
    }
}


// MARK: - MenuBarOverviewRow

struct MenuBarOverviewRow: View {
    let snapshot: QuotaSnapshot

    private var accent: Color { Color(hex: snapshot.providerID.accentColorHex) }
    private var window: QuotaWindow? { snapshot.summaryWindows.first }
    @ObservedObject private var budgetStore = ProviderMonthlyBudgetStore.shared
    private var intelligence: UsageAnalyticsIntelligence? {
        guard !snapshot.analyticsBuckets.isEmpty else { return nil }
        return UsageAnalyticsIntelligence(
            buckets: snapshot.analyticsBuckets,
            monthlyBudgetUSD: budgetStore.budgetUSD(for: snapshot.providerID)
        )
    }

    var body: some View {
        let intelligence = intelligence

        HStack(spacing: 8) {
            ProviderBrandIconView(providerID: snapshot.providerID, size: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(snapshot.accountDisplayName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(window?.leadingValueText ?? analyticsValueText(intelligence) ?? statusText)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(snapshot.fetchState == .error ? .red : rowValueColor(intelligence))
                        .monospacedDigit()
                }

                if let window {
                    QuotaProgressBar(
                        fraction: window.fractionUsed,
                        accentColor: accent,
                        height: 4,
                        pace: window.pace(providerID: snapshot.providerID),
                        segmentCount: window.segmentCount(for: snapshot.providerID)
                    )
                } else if let intelligence {
                    HStack(spacing: 4) {
                        Text("Projected month")
                        Spacer(minLength: 8)
                        Text(analyticsTodayText(intelligence))
                            .monospacedDigit()
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                } else {
                    QuotaProgressBar(
                        fraction: 0,
                        accentColor: accent,
                        height: 4,
                        pace: nil
                    )
                    .opacity(0.35)
                }
            }
        }
    }

    private func rowValueColor(_ intelligence: UsageAnalyticsIntelligence?) -> Color {
        if let window {
            return usageColor(for: window.fractionUsed, accentColor: accent)
        }

        if intelligence != nil {
            return accent
        }

        return usageColor(for: 0, accentColor: accent)
    }

    private func analyticsValueText(_ intelligence: UsageAnalyticsIntelligence?) -> String? {
        guard let intelligence else { return nil }
        if intelligence.projectedMonth.cost > 0 {
            return formattedMetricValue(intelligence.projectedMonth.cost, unit: "$")
        }
        if intelligence.projectedMonth.tokens > 0 {
            return intelligence.projectedMonth.tokens.compactString
        }
        return nil
    }

    private func analyticsTodayText(_ intelligence: UsageAnalyticsIntelligence) -> String {
        if intelligence.today.cost > 0 {
            return "\(formattedMetricValue(intelligence.today.cost, unit: "$")) today"
        }
        return "\(intelligence.today.tokens.compactString) today"
    }

    private var statusText: String {
        switch snapshot.fetchState {
        case .success:
            return "Ready"
        case .error:
            return "Error"
        case .notConfigured:
            return "Setup"
        }
    }
}


// MARK: - MiniMetadataLine

struct MiniMetadataLine: View {
    let plan: String?
    let updatedAt: Date

    var body: some View {
        HStack(spacing: 4) {
            if let plan, !plan.isEmpty {
                Text(plan)
                    .lineLimit(1)
                Text("-")
            }
            Text("Updated \(updatedAt.relativeString)")
                .lineLimit(1)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .minimumScaleFactor(0.75)
    }
}


// MARK: - FloatingOverviewPanelView

struct FloatingOverviewPanelView: View {
    @ObservedObject var appState: AppStateStore
    @StateObject private var panelStore = PinnedPanelStore.shared

    private var snapshots: [QuotaSnapshot] {
        let selected = panelStore.state(kind: .overview).selectedOverviewProviderIDs
        let candidates = appState.visibleSnapshots
            .filter { $0.providerID.isUserFacingInProviderLists && $0.hasContent }
            .sorted {
                ProviderCardOrderStore.nonisolatedRank(for: $0.providerID) < ProviderCardOrderStore.nonisolatedRank(for: $1.providerID)
            }

        let preferred = selected.compactMap { id in candidates.first { $0.providerID == id } }
        return Array((preferred.isEmpty ? candidates : preferred).prefix(4))
    }

    var body: some View {
        FloatingPanelShell(accent: ProGlassTheme.accent) {
            VStack(alignment: .leading, spacing: 10) {
                FloatingPanelHeader(title: "Limit Counter", subtitle: appState.isSyncing ? "Refreshing" : lastUpdatedText, providerID: nil)

                VStack(spacing: 8) {
                    ForEach(snapshots) { snapshot in
                        MenuBarOverviewRow(snapshot: snapshot)
                    }
                }
            }
        }
    }

    private var lastUpdatedText: String {
        guard let lastSyncDate = appState.lastSyncDate else { return "Waiting for refresh" }
        return "Updated \(lastSyncDate.relativeString)"
    }
}

#endif
