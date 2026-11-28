import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexVerifiedReadingCache

/// The last reading each Codex account fetched with a token proven to be its
/// own: meters only, never tokens. It stands in while the account's folder is
/// signed in to someone else, until each window resets.
enum CodexVerifiedReadingCache {
    struct Entry: Codable {
        let snapshot: QuotaSnapshot
        let identity: CodexAccountIdentity
    }

    static func key(for account: ProviderAccountKey) -> String {
        "codex.verifiedReading.v1.\(account.rawValue)"
    }

    static func load(for account: ProviderAccountKey, defaults: UserDefaults) -> Entry? {
        guard let data = defaults.data(forKey: key(for: account)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    static func save(_ snapshot: QuotaSnapshot, identity: CodexAccountIdentity, for account: ProviderAccountKey, defaults: UserDefaults) {
        let entry = Entry(snapshot: snapshot.withSignals([]), identity: identity)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        defaults.set(data, forKey: key(for: account))
    }

    /// The cached reading of `pinned`, with windows that have since reset
    /// dropped, dated to when it was taken. Nil when nothing current is left.
    static func standIn(
        for account: ProviderAccountKey,
        pinned: CodexAccountIdentity,
        now: Date,
        defaults: UserDefaults
    ) -> QuotaSnapshot? {
        guard let entry = load(for: account, defaults: defaults),
              entry.identity.isSameAccount(as: pinned) else {
            return nil
        }
        let cached = entry.snapshot
        let windows = cached.windows.filter { window in
            guard let resetDate = window.resetDate else { return false }
            return resetDate > now
        }
        guard !windows.isEmpty else { return nil }
        return QuotaSnapshot(
            id: cached.id,
            providerID: cached.providerID,
            displayName: cached.displayName,
            planName: cached.planName,
            windows: windows,
            stats: cached.stats,
            balances: cached.balances,
            signals: [],
            events: cached.events,
            analyticsBuckets: cached.analyticsBuckets,
            fetchState: cached.fetchState,
            fetchedAt: cached.fetchedAt,
            resetCredits: cached.resetCredits,
            accountSlot: cached.accountSlot,
            accountLabel: cached.accountLabel,
            accountFingerprint: cached.accountFingerprint
        )
    }
}

