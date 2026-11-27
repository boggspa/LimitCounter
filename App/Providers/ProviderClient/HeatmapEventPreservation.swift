import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Heatmap event preservation

/// Content-based key used to dedupe `UsageEvent`s across fetches.
///
/// Crucial detail #1: `UsageEvent.id` is a fresh `UUID()` on every
/// construction, with no provider passing an explicit id. So an
/// id-based dedupe would treat the *same underlying message* as
/// distinct events between (a) what we stored on the previous fetch
/// and (b) what the current fetch re-scanned — leading to silent
/// double-counting on the heatmap that grows on every refresh.
///
/// Crucial detail #2: `tokens` is part of the key for `.message` and
/// `.activity` events, but NOT for `.bucket` events. The two event
/// types have opposite semantics:
///
///   - `.message`: per-API-call delta. Stable across fetches. Helps
///     distinguish two legitimately distinct calls that happen to
///     fall on the same second-resolution timestamp (which can occur
///     during a busy turn). Excluding tokens would silently collapse
///     those into one event.
///
///   - `.bucket`: cumulative daily total (e.g. Gemini's daily-usage
///     endpoint). Grows on every refresh — 5M, 6M, 7M throughout the
///     day. If tokens were in the key each refresh would mint a NEW
///     event and the heatmap's "tokens today" would balloon over the
///     course of a day. Excluding tokens means each daily bucket has
///     a stable key — the fresh event simply replaces the historical
///     one in the merge.
///
/// `.activity` events typically have `tokens == nil` so the choice
/// doesn't matter there; tokens is included only for consistency with
/// `.message`.
private nonisolated struct UsageEventContentKey: Hashable {
    let timestamp: Date
    let type: UsageEvent.EventType
    let model: String?
    let tokens: Double?

    init(_ event: UsageEvent) {
        self.timestamp = event.timestamp
        self.type = event.type
        self.model = event.model
        // See doc comment above for why bucket events drop tokens.
        self.tokens = (event.type == .bucket) ? nil : event.tokens
    }
}

/// Preserves heatmap events across fetches when a provider's data
/// source has a time-window filter that would otherwise drop them.
///
/// Providers like Claude and Kimi scan local transcript files filtered
/// by modification date (typically a 30-day window), so the moment a
/// project goes untouched its events disappear from subsequent
/// snapshots even though they'd still fall within the heatmap's
/// display window. Devin reads only a single `lastSessionDate`
/// pseudo-event that gets overwritten on the next session boundary —
/// same problem, different cause.
///
/// This helper merges the events from the previously-persisted
/// snapshot for the same provider into the freshly-built snapshot,
/// deduped by content key. Trimmed to `lookbackDays` so the array
/// stays bounded — the heatmap displays 30 days but we keep 60 to
/// absorb DST edges and provide buffer if the heatmap window ever
/// grows.
///
/// Everything else on the snapshot (windows, stats, fetchState,
/// fetchedAt, planName, account identity) passes through unchanged so
/// the card keeps reflecting the latest live data.
func enrichEventsWithHistory(
    _ snapshot: QuotaSnapshot,
    lookbackDays: Int = 60,
    account: ProviderAccountKey? = nil
) -> QuotaSnapshot {
    let horizon = Date().addingTimeInterval(-Double(lookbackDays) * 24 * 60 * 60)
    guard let previous = QuotaSnapshotStore.shared.loadSnapshots()
        .first(where: { previous in
            if let account { return previous.accountKey == account }
            return previous.providerID == snapshot.providerID
        }) else {
        return snapshot
    }

    var seen = Set(snapshot.events.map(UsageEventContentKey.init))
    var combined = snapshot.events
    for event in previous.events where event.timestamp >= horizon {
        if seen.insert(UsageEventContentKey(event)).inserted {
            combined.append(event)
        }
    }

    guard combined.count != snapshot.events.count else {
        return snapshot
    }

    return QuotaSnapshot(
        id: snapshot.id,
        providerID: snapshot.providerID,
        displayName: snapshot.displayName,
        planName: snapshot.planName,
        windows: snapshot.windows,
        stats: snapshot.stats,
        balances: snapshot.balances,
        signals: snapshot.signals,
        events: combined,
        analyticsBuckets: snapshot.analyticsBuckets,
        fetchState: snapshot.fetchState,
        fetchedAt: snapshot.fetchedAt,
        resetCredits: snapshot.resetCredits,
        accountSlot: snapshot.accountSlot,
        accountLabel: snapshot.accountLabel,
        accountFingerprint: snapshot.accountFingerprint
    )
}

/// Opaque credential bag — actual shape varies per provider.
/// These values are entered or imported explicitly by the user and stored in
/// Keychain under providerID.rawValue. The app should not inspect browser
/// cookies or third-party app storage on the user's behalf.
public struct ProviderCredential: Codable {
    public let accessToken: String?
    public let accountIdentifier: String?
    public let customEndpoint: String?
    public let extraFields: [String: String]?
    public let bookmarkData: Data?

    public var normalizedAccessToken: String? {
        accessToken?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var normalizedAccountIdentifier: String? {
        accountIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(
        accessToken: String? = nil,
        accountIdentifier: String? = nil,
        customEndpoint: String? = nil,
        extraFields: [String: String]? = nil,
        bookmarkData: Data? = nil
    ) {
        self.accessToken = accessToken
        self.accountIdentifier = accountIdentifier
        self.customEndpoint = customEndpoint
        self.extraFields = extraFields
        self.bookmarkData = bookmarkData
    }

    private enum CodingKeys: String, CodingKey {
        case accessToken
        case accountIdentifier
        case customEndpoint
        case extraFields
        case bearerToken
        case bookmarkData
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
            ?? container.decodeIfPresent(String.self, forKey: .bearerToken)
        accountIdentifier = try container.decodeIfPresent(String.self, forKey: .accountIdentifier)
        customEndpoint = try container.decodeIfPresent(String.self, forKey: .customEndpoint)
        extraFields = try container.decodeIfPresent([String: String].self, forKey: .extraFields)
        bookmarkData = try container.decodeIfPresent(Data.self, forKey: .bookmarkData)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(accessToken, forKey: .accessToken)
        try container.encodeIfPresent(accountIdentifier, forKey: .accountIdentifier)
        try container.encodeIfPresent(customEndpoint, forKey: .customEndpoint)
        try container.encodeIfPresent(extraFields, forKey: .extraFields)
        try container.encodeIfPresent(bookmarkData, forKey: .bookmarkData)
    }

    public var normalizedCustomEndpoint: String? {
        Self.normalized(customEndpoint)
    }

    public var isEmpty: Bool {
        normalizedAccessToken == nil
            && normalizedAccountIdentifier == nil
            && normalizedCustomEndpoint == nil
            && (extraFields?.isEmpty ?? true)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

nonisolated struct CodexSessionCredentialValues: Equatable {
    let accessToken: String
    let accountIdentifier: String?
}

nonisolated enum CodexSessionCredentialParser {
    static func parse(_ json: [String: Any]) -> CodexSessionCredentialValues? {
        let tokenContainer = json["tokens"] as? [String: Any]
        guard let accessToken = (tokenContainer?["access_token"] as? String)
                ?? (json["access_token"] as? String),
              !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let accountIdentifier = (tokenContainer?["account_id"] as? String)
            ?? (json["account_id"] as? String)
        return CodexSessionCredentialValues(
            accessToken: accessToken,
            accountIdentifier: accountIdentifier
        )
    }
}

