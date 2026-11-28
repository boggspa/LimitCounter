import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit

// MARK: - QuotaSnapshot (extension)

extension QuotaSnapshot {

    /// The same reading filed under an account. The coordinator stamps every
    /// snapshot it stores with the slot it scheduled, so a provider client that
    /// knows nothing about accounts still lands in the right place.
    public func withAccount(
        slot: String,
        label: String?,
        fingerprint: String?
    ) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: slot,
            accountLabel: label,
            accountFingerprint: fingerprint,
            apiUsage: apiUsage
        )
    }
    public func withSignals(_ newSignals: [QuotaSignal]) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: newSignals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }
    /// Unions the signals a provider attached to this snapshot with signals
    /// the app's own cross-snapshot detector derived for the same provider.
    ///
    /// The two sources describe different things and both are legitimate: a
    /// provider signal reports something about the fetch that produced *this*
    /// snapshot (a stale local cache, a plan notice), while a detected signal
    /// reports a change observed *between* fetches. `withSignals` replaces,
    /// which silently discarded everything the provider supplied, so callers
    /// holding both lists must use this instead.
    ///
    /// Provider signals keep their original order and come first; detected
    /// signals are appended in the order given. A detected signal matching a
    /// provider signal on kind, window label, title and message is dropped as
    /// a duplicate — `QuotaSignal` is `Hashable` but carries a fresh `id` and
    /// its own `detectedAt`, so identity has to be compared on content.
    public func mergingSignals(_ detectedSignals: [QuotaSignal]) -> QuotaSnapshot {
        guard !detectedSignals.isEmpty else { return self }
        guard !signals.isEmpty else { return withSignals(detectedSignals) }

        var identities = Set(signals.map(QuotaSignalIdentity.init))
        var combined = signals
        for signal in detectedSignals where identities.insert(QuotaSignalIdentity(signal)).inserted {
            combined.append(signal)
        }

        return withSignals(combined)
    }
    public func withWindows(_ newWindows: [QuotaWindow]) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: newWindows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }
    public func withEvents(_ newEvents: [UsageEvent]) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: newEvents,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }
    /// The same reading with the admin-key API cost report attached (or
    /// cleared). Everything the provider reported is untouched.
    public func withAPIUsage(_ report: QuotaAPIUsageReport?) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: report
        )
    }
    public func withResetCredits(_ credits: QuotaResetCreditSummary?) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: credits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }
}

#endif
