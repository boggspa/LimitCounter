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
}

#endif
