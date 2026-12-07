import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif



// MARK: - DevinProviderClient (extension)

extension DevinProviderClient {
    func mergeSnapshots(_ states: [DevinStateSnapshot], multiUser: Bool) -> QuotaSnapshot {
        guard let first = states.first else {
            return QuotaSnapshot(
                providerID: .devin,
                displayName: "Devin",
                planName: "Unknown",
                windows: [],
                stats: [],
                balances: [],
                signals: [],
                events: [],
                fetchState: .success,
                fetchedAt: Date()
            )
        }
        if states.count == 1 {
            return makeSnapshot(from: first, accountQualifier: nil)
        }
        // Multiple accounts: merge all windows/balances/stats/signals/events.
        //
        // Each account's meters need a label of their own: the period layout
        // and the reset detector both key a window on provider, label, kind
        // and unit, so two "Daily quota" windows would collapse into one row
        // and one reset trail. The qualifier is an ordinal and never anything
        // from `accountIdentityText`. Window labels are stored in the App
        // Group cache the widget reads and in the CloudKit payload, and
        // `QuotaSnapshot` promises those never carry an email or a display
        // name. The ordinal follows the hashed identity rather than the row
        // order, which the reader sorts by payload length, a value that moves
        // as usage digits do; a label that swapped accounts between fetches
        // would read as a reset.
        //
        // When the cache names the signed-in account, that account is the one
        // Devin's own sidebar popover shows and the only one the editor keeps
        // refreshing, so its meters take the plain labels ("Daily quota",
        // "Extra usage balance" — the latter is what the Usage Credits row
        // looks for). Rows left behind by accounts that signed out are still
        // numbered among themselves, but their expired windows are dropped
        // quietly: opening Devin would not refresh them, so a "reading is
        // stale" warning would ask for something that cannot help.
        let signedIn = states.filter { $0.isSignedIn == true }
        let current: DevinStateSnapshot? = signedIn.count == 1 ? signedIn[0] : nil
        let others = current == nil ? states : states.filter { $0.isSignedIn != true }
        var labelled: [(state: DevinStateSnapshot, qualifier: String?, reportsStaleness: Bool)] = []
        if let current {
            labelled.append((current, nil, true))
        }
        for (index, state) in Self.orderedForLabelling(others).enumerated() {
            labelled.append((state, "account \(index + 1)", current == nil))
        }
        var allWindows: [QuotaWindow] = []
        var allBalances: [QuotaBalance] = []
        var allStats: [QuotaStat] = []
        var allSignals: [QuotaSignal] = []
        var allEvents: [UsageEvent] = []
        var planNames: [String] = []
        for entry in labelled {
            let snap = makeSnapshot(
                from: entry.state,
                accountQualifier: entry.qualifier,
                reportsStaleness: entry.reportsStaleness
            )
            allWindows.append(contentsOf: snap.windows)
            allBalances.append(contentsOf: snap.balances)
            allStats.append(contentsOf: snap.stats)
            allSignals.append(contentsOf: snap.signals)
            allEvents.append(contentsOf: snap.events)
            if let pName = snap.planName, !planNames.contains(pName) {
                planNames.append(pName)
            }
        }
        return QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: planNames.joined(separator: " / "),
            windows: allWindows,
            stats: allStats,
            balances: allBalances,
            signals: allSignals,
            events: allEvents,
            fetchState: .success,
            // Every account is read from the same `state.vscdb`, so they share
            // one cache timestamp. Reporting `Date()` here would have claimed
            // the merged reading was fresh — the single-account path above
            // already reports the editor's last write, and a snapshot that
            // carries a "reading is stale" signal must not also claim it was
            // just fetched.
            fetchedAt: states.compactMap(\.cachedAt).min() ?? Date(),
            // One reading covers every account in the cache, so its identity
            // is the set of them: an account signing in or out changes it,
            // which is what the reset detector needs to restart its trail.
            accountFingerprint: Self.accountFingerprint(for: states)
        )
    }
}
