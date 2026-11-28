import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - SnapshotBalanceListView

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

