import SwiftUI
import AppKit

#if os(macOS)

// MARK: - FloatingProviderPanelView

struct FloatingProviderPanelView: View {
    @ObservedObject var appState: AppStateStore
    let providerID: ProviderID

    private var snapshot: QuotaSnapshot? {
        appState.visibleSnapshots.first { $0.providerID == providerID }
    }

    private var accent: Color {
        Color(hex: providerID.accentColorHex)
    }

    var body: some View {
        FloatingPanelShell(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                if let snapshot {
                    FloatingPanelHeader(
                        title: snapshot.displayName,
                        subtitle: [snapshot.displayPlanName, "Updated \(snapshot.fetchedAt.relativeString)"].compactMap { $0 }.joined(separator: " - "),
                        providerID: snapshot.providerID
                    )

                    if snapshot.fetchState == .error {
                        MiniStatusRow(title: "Update failed", systemImage: "exclamationmark.triangle.fill", color: .red)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(snapshot.compactSummaryWindows) { window in
                                MiniQuotaWindowRow(window: window, providerID: snapshot.providerID, accent: accent)
                            }

                            if !snapshot.analyticsBuckets.isEmpty {
                                MiniUsageIntelligenceView(providerID: snapshot.providerID, buckets: snapshot.analyticsBuckets, accent: accent)
                            }
                        }
                    }
                } else {
                    FloatingPanelHeader(title: providerID.displayName, subtitle: "No usage data", providerID: providerID)
                }
            }
        }
    }
}


// MARK: - FloatingPanelShell

struct FloatingPanelShell<Content: View>: View {
    let accent: Color
    @ViewBuilder let content: Content

    var body: some View {
        ZStack {
            LiquidGlassBackdrop(style: .liquidGlass, intensity: .floatingPanel)
            content
                .padding(12)
                .background(
                    GlassPanel(
                        style: .panel,
                        accent: accent,
                        shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
                        intensity: .floatingPanel
                    )
                )
                .padding(8)
        }
        .preferredColorScheme(.dark)
    }
}


// MARK: - FloatingPanelHeader

struct FloatingPanelHeader: View {
    let title: String
    let subtitle: String
    let providerID: ProviderID?

    var body: some View {
        HStack(spacing: 8) {
            if let providerID {
                ProviderBrandIconView(providerID: providerID, size: 22)
            } else {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(ProGlassTheme.accent)
                    .frame(width: 22, height: 22)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}


#endif
