import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - DashboardView (extension)

extension DashboardView {
    var visibleSnapshots: [QuotaSnapshot] {
        appState.visibleSnapshots.filter { visibilityStore.isVisible($0.providerID) }
    }
    /// One card per account. Codex's local telemetry belongs to its primary
    /// account, so only that card combines the two; any other Codex account
    /// gets a card of its own rather than being dropped.
    var dashboardCards: [DashboardCardItem] {
        let snapshots = visibleSnapshots
        let allSnapshots = appState.snapshots

        var cards: [DashboardCardItem] = []

        if visibilityStore.isVisible(.heatmap) {
            cards.append(.heatmap(snapshots: appState.snapshots, modelUsage: appState.modelUsage))
        }

        let usageSnapshot = snapshots.first { $0.providerID == .openai && $0.isPrimaryAccount }
        let telemetrySnapshot = allSnapshots.first {
            $0.providerID == .codexTelemetry && $0.fetchState == .success && $0.hasContent
        }
        var combinedAccount: ProviderAccountKey?
        if let usageSnapshot, let telemetrySnapshot {
            cards.append(.combinedCodex(usageSnapshot: usageSnapshot, telemetrySnapshot: telemetrySnapshot))
            combinedAccount = usageSnapshot.accountKey
        }

        for snapshot in snapshots
        where snapshot.providerID != .codexTelemetry && snapshot.accountKey != combinedAccount {
            cards.append(.snapshot(snapshot))
        }

        let cardsByKey = Dictionary(cards.map { ($0.orderKey, $0) }, uniquingKeysWith: { first, _ in first })
        return orderStore.sortedCards(Array(cardsByKey.keys)).compactMap { cardsByKey[$0] }
    }
    func snapshotFor(_ providerID: ProviderID) -> QuotaSnapshot? {
        appState.snapshots.first { $0.providerID == providerID }
    }
    func routeForProvider(_ providerID: ProviderID) -> DashboardRoute? {
        routeForAccount(.primary(providerID))
    }
    func routeForAccount(_ account: ProviderAccountKey) -> DashboardRoute? {
        guard let snapshot = appState.snapshots.first(where: { $0.accountKey == account }) else { return nil }

        if account == .primary(.openai),
           let telemetrySnapshot = appState.snapshots.first(where: { $0.providerID == .codexTelemetry && $0.fetchState == .success && $0.hasContent }) {
            return .codexCombined(usageSnapshot: snapshot, telemetrySnapshot: telemetrySnapshot)
        }

        return .provider(snapshot)
    }
    func openPendingAccountRoute() {
        guard let account = appState.pendingDeepLinkAccountKey,
              let route = routeForAccount(account) else { return }
        navigationPath = NavigationPath()
        navigationPath.append(route)
        appState.pendingDeepLinkAccountKey = nil
    }
    var lastSyncText: String {
        if appState.isSyncing {
            return "Refreshing now"
        }
        if let lastSyncDate = appState.lastSyncDate {
            return "Updated \(lastSyncDate.relativeString)"
        }
        return "Awaiting first refresh"
    }
    @ViewBuilder
    func dashboardCardList(isDesktop: Bool) -> some View {
        // Wrapping the card stack in `GlassEffectContainer` lets the
        // OS render all of the per-card Liquid Glass surfaces in a
        // single shared pass — they share specular lighting, edge
        // lensing, and can morph together during scroll. The default
        // spacing parameter controls how closely-stacked glass blobs
        // start visually merging; the dashboard's 10-12pt gap is wide
        // enough that we don't need a tighter value.
        if #available(macOS 26.0, iOS 26.0, *) {
            GlassEffectContainer {
                dashboardCardLazyStack(isDesktop: isDesktop)
            }
        } else {
            dashboardCardLazyStack(isDesktop: isDesktop)
        }
    }
    func dashboardCardLazyStack(isDesktop: Bool) -> some View {
        let cards = dashboardCards
        let isCompact = layoutModeStore.mode.isCompact
        return LazyVStack(spacing: isDesktop ? 12 : 10) {
            if isCompact {
                compactLayoutBody(isDesktop: isDesktop)
            } else if cards.isEmpty {
                GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
                    emptyDashboardState
                }
            } else {
                ForEach(cards) { item in
                    dashboardCard(item)
                }
            }
        }
        .reorderStack(
            controller: cardReorder,
            order: isCompact ? compactStackOrder : cards.map(\.id),
            accent: cardAccent,
            onMove: { key, gap in
                if layoutModeStore.mode.isCompact {
                    moveCompactStackItem(key, toGap: gap)
                } else {
                    moveCard(key, toGap: gap, among: dashboardCards)
                }
            },
            phantom: cardPhantom
        )
        .frame(maxWidth: isDesktop ? 760 : .infinity, alignment: .topLeading)
    }
    /// Compact layout: a single tall card lists every visible
    /// provider's meters back-to-back, with the activity heatmap kept
    /// as its own card below. The provider order matches the standard
    /// layout's `dashboardCards` (so user reordering carries over).
    @ViewBuilder
    func compactLayoutBody(isDesktop: Bool) -> some View {
        let snapshots = orderedCompactSnapshots()
        if !isDesktop {
            ModelUsageSummaryCard { navigationPath.append(DashboardRoute.modelUsage) }
        }
        if snapshots.isEmpty {
            GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
                emptyDashboardState
            }
        } else {
            let showsHeatmap = visibilityStore.isVisible(.heatmap)
            let heatmapLeads = showsHeatmap && heatmapSortsAboveCompactStack(snapshots)

            if heatmapLeads {
                compactHeatmapCard
            }

            Group {
                if layoutModeStore.mode == .compactPeriod {
                    PeriodCompactDashboardCardView(snapshots: snapshots)
                } else {
                    CompactDashboardCardView(snapshots: snapshots, orderStore: orderStore)
                }
            }
            .reorderItem(Self.compactMetersKey, controller: cardReorder)

            if showsHeatmap && !heatmapLeads {
                compactHeatmapCard
            }
        }
    }
    var compactHeatmapCard: some View {
        let key = ProviderAccountKey.primary(.heatmap).rawValue
        return LLMActivityHeatmapView(snapshots: appState.snapshots, modelUsage: appState.modelUsage)
            .overlay(alignment: .top) { cardGrip(key: key, label: "Activity") }
            .reorderItem(key, controller: cardReorder)
    }
    /// Compact mode folds every provider into a single card, so the
    /// heatmap can only sit above or below that stack. It leads when the
    /// user has dragged it above the first visible provider in the
    /// standard layout.
    func heatmapSortsAboveCompactStack(_ snapshots: [QuotaSnapshot]) -> Bool {
        guard let first = snapshots.first else { return false }
        return orderStore.sortedCards([first.accountKey, .primary(.heatmap)]).first == .primary(.heatmap)
    }
    var compactStackOrder: [String] {
        let snapshots = orderedCompactSnapshots()
        guard visibilityStore.isVisible(.heatmap), !snapshots.isEmpty else { return [Self.compactMetersKey] }
        let heatmap = ProviderAccountKey.primary(.heatmap).rawValue
        return heatmapSortsAboveCompactStack(snapshots)
            ? [heatmap, Self.compactMetersKey]
            : [Self.compactMetersKey, heatmap]
    }
    /// In the compact layouts only the heatmap moves, to above the meters
    /// (gap 0) or below them.
    func moveCompactStackItem(_ key: String, toGap gap: Int) {
        guard key == ProviderAccountKey.primary(.heatmap).rawValue else { return }
        let providers = orderedCompactSnapshots().map(\.accountKey)
        orderStore.move(
            .primary(.heatmap),
            toGap: gap == 0 ? 0 : providers.count,
            among: [.primary(.heatmap)] + providers
        )
    }
    func moveCard(_ key: String, toGap gap: Int, among cards: [DashboardCardItem]) {
        guard let card = ProviderAccountKey(rawValue: key) else { return }
        orderStore.move(card, toGap: gap, among: cards.map(\.orderKey))
    }
    func cardAccent(_ key: String) -> Color {
        ProviderAccountKey(rawValue: key).map { Color(hex: $0.providerID.accentColorHex) } ?? ProGlassTheme.accent
    }
    @ViewBuilder
    func cardPhantom(_ key: String) -> some View {
        if let card = ProviderAccountKey(rawValue: key) {
            ReorderPhantomChip(
                providerID: card.providerID,
                title: dashboardCards.first { $0.orderKey == card }?.title
                    ?? (card.providerID == .heatmap ? "Activity" : card.providerID.displayName)
            )
        }
    }
    func cardGrip(key: String, label: String) -> some View {
        ReorderGrip(key: key, label: label, style: .bar, controller: cardReorder)
            .padding(.top, 1)
    }
    /// Returns visible snapshots in the same order the standard layout
    /// produces — respecting `ProviderCardOrderStore` ranks and the
    /// alphabetical tiebreaker.
    func orderedCompactSnapshots() -> [QuotaSnapshot] {
        let snapshots = visibleSnapshots.filter { $0.providerID != .codexTelemetry }
        let snapshotsByKey = Dictionary(
            snapshots.map { ($0.accountKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return orderStore.sortedCards(Array(snapshotsByKey.keys)).compactMap { snapshotsByKey[$0] }
    }
    @ViewBuilder
    func dashboardCard(_ item: DashboardCardItem) -> some View {
        Group {
            if let route = item.navigationRoute {
                NavigationLink(value: route) {
                    item.cardView(isRefreshing: appState.isSyncing)
                }
            } else {
                item.cardView(isRefreshing: appState.isSyncing)
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { cardGrip(key: item.id, label: item.title) }
        .reorderItem(item.id, controller: cardReorder)
    }
}
