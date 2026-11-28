import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokSnapshotRetention

/// Activity-only refreshes do not constitute a quota measurement. Retain
/// the original reading timestamp while still accepting newly captured events.
nonisolated enum GrokSnapshotRetention {
    static func preservingReading(in snapshot: QuotaSnapshot, previous: QuotaSnapshot?) -> QuotaSnapshot {
        guard snapshot.providerID == .grok, snapshot.windows.isEmpty,
              let previous, previous.accountKey == snapshot.accountKey,
              previous.fetchState.isHealthy, !previous.windows.isEmpty else { return snapshot }
        return QuotaSnapshot(
            id: previous.id, providerID: snapshot.providerID, displayName: snapshot.displayName,
            planName: previous.planName, windows: previous.windows, stats: previous.stats,
            balances: previous.balances, signals: [], events: snapshot.events,
            fetchState: previous.fetchState, fetchedAt: previous.fetchedAt,
            accountSlot: snapshot.accountSlot, accountLabel: snapshot.accountLabel,
            accountFingerprint: previous.accountFingerprint
        )
    }
}

