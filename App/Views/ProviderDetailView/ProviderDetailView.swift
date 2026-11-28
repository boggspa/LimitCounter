import Charts
import SwiftUI

// MARK: - ProviderDetailView
struct ProviderDetailView: View {
    let snapshot: QuotaSnapshot
    @ObservedObject var resetLedger = QuotaResetLedgerStore.shared

    var accent: Color { Color(hex: snapshot.providerID.accentColorHex) }

    var body: some View {
        ZStack {
            LiquidGlassBackdrop(intensity: .settings)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    GlassCardContainer(style: .header, accent: accent, cornerRadius: 18) {
                        providerHeader
                    }

                    Divider().overlay(Color.white.opacity(0.12))

                    if !snapshot.hasContent {
                        GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                            emptyWindowsView
                        }
                    } else {
                        if !snapshot.signals.isEmpty {
                            signalsSection
                        }

                        if !snapshot.windows.isEmpty {
                            windowsSection
                        }

                        if snapshot.resetCredits != nil || !resetHistoryRows.isEmpty {
                            resetsSection
                        }

                        if !snapshot.analyticsBuckets.isEmpty {
                            analyticsSection
                        }

                        if snapshot.statsSectionTitle != nil {
                            statsSection
                        }

                    }

                    if snapshot.balancesSectionTitle != nil {
                        balancesSection
                    }

                    GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                        integrationSection
                    }

                    GlassCardContainer(style: .hud, accent: accent, cornerRadius: 14) {
                        metaSection
                    }
                }
                .padding(10)
            }
        }
        .navigationTitle(snapshot.accountDisplayName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - Header













}



