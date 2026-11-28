import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.
// MARK: - QuotaSnapshotStore
public final class QuotaSnapshotStore {

    public static let shared = QuotaSnapshotStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let snapshotsKey = "cachedQuotaSnapshots"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let defaultsOverride: UserDefaults?

    /// One snapshot as last written: its JSON, and the snapshot that JSON
    /// decodes back to (dates lose their fractional seconds on the way).
    private struct EncodedSnapshot {
        let json: Data
        let stored: QuotaSnapshot
    }

    /// A sync upserts each provider in turn, and every upsert used to decode
    /// and re-encode every provider's snapshot. The stored bytes and what
    /// they decode to are remembered, so a load decodes nothing while those
    /// bytes are unchanged, and a save encodes only the snapshots that differ
    /// from their last-written JSON. Both are checked against the stored
    /// bytes, so a write by the widget or another store is always picked up.
    private let memoLock = NSLock()
    private var loaded: (data: Data, snapshots: [QuotaSnapshot])?
    private var encodedByAccount: [ProviderAccountKey: EncodedSnapshot] = [:]

    private var defaults: UserDefaults {
        if let defaultsOverride { return defaultsOverride }
        return UserDefaults(suiteName: appGroupID) ?? .standard
    }

    public init(defaults: UserDefaults? = nil) {
        defaultsOverride = defaults
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Read

    public func loadSnapshots() -> [QuotaSnapshot] {
        guard let data = defaults.data(forKey: snapshotsKey) else {
            return []
        }
        memoLock.lock()
        let remembered = loaded
        memoLock.unlock()
        if let remembered, remembered.data == data {
            return remembered.snapshots
        }

        guard let snapshots = try? decoder.decode([QuotaSnapshot].self, from: data) else {
            return []
        }
        let cleaned = snapshots.map { CodexActivityHistory.cleaned($0) }
        if cleaned != snapshots {
            save(cleaned)
        } else {
            memoLock.lock()
            loaded = (data, cleaned)
            memoLock.unlock()
        }
        return cleaned
    }

    /// The provider's primary account. Callers that never asked about accounts
    /// keep getting what they always got; a provider with only secondary
    /// accounts stored (not a state the coordinator produces) yields the first.
    public func snapshot(for providerID: ProviderID) -> QuotaSnapshot? {
        let matching = loadSnapshots().filter { $0.providerID == providerID }
        return matching.first { $0.isPrimaryAccount } ?? matching.first
    }

    public func snapshot(for account: ProviderAccountKey) -> QuotaSnapshot? {
        loadSnapshots().first { $0.accountKey == account }
    }

    /// Every stored account of one provider, primary first, then in the order
    /// the accounts were added.
    public func snapshots(for providerID: ProviderID) -> [QuotaSnapshot] {
        loadSnapshots()
            .filter { $0.providerID == providerID }
            .sorted { ProviderAccountRegistry.nonisolatedRank(for: $0.accountKey) < ProviderAccountRegistry.nonisolatedRank(for: $1.accountKey) }
    }

    // MARK: - Write

    /// Upserts a single account snapshot, preserving every other account and
    /// provider. Call WidgetCenter.shared.reloadAllTimelines() after this from
    /// the main app.
    public func upsert(_ snapshot: QuotaSnapshot) {
        var current = loadSnapshots()
        current.removeAll { $0.accountKey == snapshot.accountKey }
        current.append(snapshot)
        save(current)
    }

    /// Replaces all snapshots atomically.
    public func replaceAll(_ snapshots: [QuotaSnapshot]) {
        save(snapshots)
    }

    // MARK: - Clear

    /// Removes every account of the provider.
    public func clear(providerID: ProviderID) {
        var current = loadSnapshots()
        current.removeAll { $0.providerID == providerID }
        save(current)
    }

    public func clear(account: ProviderAccountKey) {
        var current = loadSnapshots()
        current.removeAll { $0.accountKey == account }
        save(current)
    }

    public func clearAll() {
        defaults.removeObject(forKey: snapshotsKey)
        memoLock.lock()
        loaded = nil
        encodedByAccount = [:]
        memoLock.unlock()
    }

    // MARK: - Staleness

    /// Returns true if the stored snapshot is older than `threshold` seconds.
    public func isStale(providerID: ProviderID, threshold: TimeInterval = 3600) -> Bool {
        guard let snap = snapshot(for: providerID) else { return true }
        return Date().timeIntervalSince(snap.fetchedAt) > threshold
    }

    // MARK: - Private

    private func save(_ snapshots: [QuotaSnapshot]) {
        // Apply this on writes too, so an older synced snapshot cannot restore
        // diagnostic markers that were already removed from local history.
        let cleaned = snapshots.map { CodexActivityHistory.cleaned($0) }
        memoLock.lock()
        let previous = encodedByAccount
        memoLock.unlock()

        // The array's JSON is its elements' JSON joined, so an unchanged
        // snapshot's last-written JSON is reused as it stands.
        var written: [ProviderAccountKey: EncodedSnapshot] = [:]
        var stored: [QuotaSnapshot] = []
        stored.reserveCapacity(cleaned.count)
        var data = Data("[".utf8)
        for snapshot in cleaned {
            let encoded: EncodedSnapshot
            if let last = previous[snapshot.accountKey], last.stored == snapshot {
                encoded = last
            } else {
                guard let json = try? encoder.encode(snapshot),
                      let roundTripped = try? decoder.decode(QuotaSnapshot.self, from: json) else {
                    return
                }
                encoded = EncodedSnapshot(json: json, stored: roundTripped)
            }
            if !stored.isEmpty {
                data.append(UInt8(ascii: ","))
            }
            data.append(encoded.json)
            stored.append(encoded.stored)
            written[snapshot.accountKey] = encoded
        }
        data.append(UInt8(ascii: "]"))

        defaults.set(data, forKey: snapshotsKey)
        memoLock.lock()
        loaded = (data, stored)
        encodedByAccount = written
        memoLock.unlock()
    }
}








