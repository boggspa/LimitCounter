import SwiftUI
import AppKit

#if os(macOS)

// MARK: - MenuBarPopoverView

extension MenuBarPopoverView {

    var header: some View {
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
    var providerSwitcher: some View {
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
    var overviewSection: some View {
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
    func focusedProviderSection(_ snapshot: QuotaSnapshot) -> some View {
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
    var emptyState: some View {
        GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 18, intensity: .popover) {
            MiniStatusRow(title: "No usage data available", systemImage: "chart.bar", color: .secondary)
                .padding(.vertical, 18)
        }
    }
    var footerActions: some View {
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
    var lastUpdatedText: String {
        guard let lastSyncDate = appState.lastSyncDate else { return "Waiting for first refresh" }
        return "Updated \(lastSyncDate.relativeString)"
    }
}

#endif
