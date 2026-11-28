import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexAccountIdentityRegistry

/// Which ChatGPT account each Codex account last fetched as, so two accounts
/// in the app that read the same ChatGPT account can say so instead of
/// showing identical meters under two names.
enum CodexAccountIdentityRegistry {
    struct Entry: Codable {
        let identity: CodexAccountIdentity
        let seenAt: Date
    }

    static let key = "codex.accountIdentities.v1"
    /// A removed account stops counting once it has not fetched for this long.
    static let freshness: TimeInterval = 24 * 60 * 60

    static func record(_ identity: CodexAccountIdentity, for account: ProviderAccountKey, now: Date, defaults: UserDefaults) {
        var entries = load(defaults: defaults)
        entries[account.rawValue] = Entry(identity: identity, seenAt: now)
        entries = entries.filter { now.timeIntervalSince($0.value.seenAt) <= freshness }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }

    /// Other accounts that recently fetched as `identity`.
    static func accounts(
        matching identity: CodexAccountIdentity,
        excluding account: ProviderAccountKey,
        now: Date,
        defaults: UserDefaults
    ) -> [String] {
        load(defaults: defaults)
            .filter { rawValue, entry in
                rawValue != account.rawValue
                    && now.timeIntervalSince(entry.seenAt) <= freshness
                    && entry.identity.isSameAccount(as: identity)
            }
            .keys
            .sorted()
    }

    private static func load(defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return entries
    }
}

