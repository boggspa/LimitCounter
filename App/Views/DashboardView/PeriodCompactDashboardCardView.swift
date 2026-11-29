import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif

// MARK: - PeriodCompactDashboardCardView

/// Compact layout, "Period" style: the same stacked meter rows as
/// `CompactDashboardCardView`, but regrouped under the reset period they
/// belong to (5H / Daily / Weekly / Monthly + API) instead of under
/// their provider. Rows keep the provider accent on the bar, and name
/// their provider inline since there is no per-provider header.
struct PeriodCompactDashboardCardView: View {
    let snapshots: [QuotaSnapshot]
    @ObservedObject var meterOrderStore = MeterOrderStore.shared

    private var sections: [QuotaPeriodSection] {
        QuotaPeriodSection.sections(from: snapshots)
    }

    var body: some View {
        let orderedSections = sections
        VStack(alignment: .leading, spacing: 14) {
            if !orderedSections.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(orderedSections) { section in
                        sectionBlock(section)
                        if section.id != orderedSections.last?.id {
                            Divider().overlay(Color.white.opacity(0.08))
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassCardBackground(accent: ProGlassTheme.accent, cornerRadius: 16)
            }
            if !snapshots.flatMap(\.usageCreditRows).isEmpty {
                readoutBlock(title: "Usage Credits", naturalRows: snapshots.flatMap(\.usageCreditRows).map(CompactReadout.credits),
                             scope: MeterOrderStore.scopeForUsageCredits)
            }
            if !snapshots.compactMap(\.availableResets).isEmpty {
                readoutBlock(title: "Resets Available", naturalRows: snapshots.compactMap(\.availableResets).map(CompactReadout.resets),
                             scope: MeterOrderStore.scopeForAvailableResets)
            }
        }
    }



    static var previews: some View {
        DashboardView()
            .environmentObject(AppStateStore())
            .preferredColorScheme(.dark)
    }
}

struct DashboardView_Previews: PreviewProvider {
    static var previews: some View {
        DashboardView()
            .environmentObject(AppStateStore())
            .preferredColorScheme(.dark)
    }
}
