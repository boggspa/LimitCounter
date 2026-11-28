import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralWebReadingCache

/// The last subscription-page reading of each Mistral account: parsed numbers
/// only, never cookies or page HTML. When the page cannot be read — the
/// session ended, the network failed — the account shows this reading, marked
/// stale, instead of dropping its API meter or borrowing another account's.
enum MistralWebReadingCache {
    struct Entry: Codable, Equatable {
        let reading: MistralWebSubscriptionResult
        let fetchedAt: Date
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    static func key(for account: ProviderAccountKey) -> String {
        "mistral.webReading.v1.\(account.rawValue)"
    }

    static func load(for account: ProviderAccountKey, defaults: UserDefaults? = nil) -> Entry? {
        let defaults = defaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard let data = defaults.data(forKey: key(for: account)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    static func save(
        _ reading: MistralWebSubscriptionResult,
        fetchedAt: Date,
        for account: ProviderAccountKey,
        defaults: UserDefaults? = nil
    ) {
        let defaults = defaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard let data = try? JSONEncoder().encode(Entry(reading: reading, fetchedAt: fetchedAt)) else { return }
        defaults.set(data, forKey: key(for: account))
    }

    static func clear(for account: ProviderAccountKey, defaults: UserDefaults? = nil) {
        let defaults = defaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        defaults.removeObject(forKey: key(for: account))
    }
}

