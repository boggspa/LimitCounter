import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.

// MARK: - ProviderAccountRegistry

/// The accounts each provider tracks beyond its primary one, with the labels
/// the user gave them. Lives in the App Group so the widget can label rows too.
@MainActor
public final class ProviderAccountRegistry: ObservableObject {
    public static let shared = ProviderAccountRegistry()

    private nonisolated static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private nonisolated static let recordsKey = "providerAccountRecords.v1"
    private nonisolated static let maxAccountsPerProvider = 8

    @Published public private(set) var records: [ProviderAccountRecord]

    private let defaultsOverride: UserDefaults?

    private var defaults: UserDefaults {
        if let defaultsOverride { return defaultsOverride }
        return UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    public convenience init(defaults: UserDefaults) {
        self.init(defaultsProvider: defaults)
    }

    private init(defaultsProvider: UserDefaults? = nil) {
        self.defaultsOverride = defaultsProvider
        self.records = Self.load(from: defaultsProvider ?? (UserDefaults(suiteName: Self.appGroupID) ?? .standard))
    }

    // MARK: Reading

    /// Secondary accounts of one provider, oldest first.
    public func accounts(for providerID: ProviderID) -> [ProviderAccountRecord] {
        Self.accounts(for: providerID, in: records)
    }

    /// Every account key the coordinator should refresh for a provider: the
    /// primary, then the secondaries in the order they were added.
    public func keys(for providerID: ProviderID) -> [ProviderAccountKey] {
        [.primary(providerID)] + accounts(for: providerID).map(\.key)
    }

    public func record(for key: ProviderAccountKey) -> ProviderAccountRecord? {
        records.first { $0.key == key }
    }

    public func label(for key: ProviderAccountKey) -> String? {
        record(for: key)?.label
    }

    public func canAddAccount(for providerID: ProviderID) -> Bool {
        providerID.supportsAdditionalAccounts
            && accounts(for: providerID).count < Self.maxAccountsPerProvider
    }

    // MARK: Writing

    /// iOS mirrors only the account roster and labels, never Mac credentials.
    /// The caller supplies the merged cache so failed providers keep their rows.
    public func reconcileSyncedAccounts(from snapshots: [QuotaSnapshot]) {
        let existing = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var positions: [ProviderID: Int] = [:]
        var seen = Set<ProviderAccountKey>()
        let synced: [ProviderAccountRecord] = snapshots.compactMap { snapshot in
            guard !snapshot.isPrimaryAccount, snapshot.providerID.supportsAdditionalAccounts,
                  seen.insert(snapshot.accountKey).inserted else { return nil }
            positions[snapshot.providerID, default: 0] += 1
            return ProviderAccountRecord(
                providerID: snapshot.providerID, slot: snapshot.accountSlot,
                label: snapshot.accountLabel ?? existing[snapshot.accountKey]?.label ?? "Account \(positions[snapshot.providerID]! + 1)",
                createdAt: existing[snapshot.accountKey]?.createdAt ?? snapshot.fetchedAt,
                position: positions[snapshot.providerID]!
            )
        }
        guard synced != records else { return }
        records = synced
        save()
    }

    /// Adds a secondary account and returns it. A blank label gets a numbered
    /// default so the card never shows an empty chip.
    @discardableResult
    public func addAccount(for providerID: ProviderID, label: String) -> ProviderAccountRecord? {
        guard canAddAccount(for: providerID) else { return nil }
        var slot = ProviderAccountKey.makeSlot()
        while records.contains(where: { $0.providerID == providerID && $0.slot == slot }) {
            slot = ProviderAccountKey.makeSlot()
        }
        let siblings = accounts(for: providerID)
        let resolvedLabel = Self.resolvedLabel(label, existingCount: siblings.count)
        let position = (siblings.map(\.position).max() ?? 0) + 1
        let record = ProviderAccountRecord(providerID: providerID, slot: slot, label: resolvedLabel, position: position)
        records.append(record)
        save()
        return record
    }

    public func rename(_ key: ProviderAccountKey, to label: String) {
        guard let index = records.firstIndex(where: { $0.key == key }) else { return }
        let resolved = Self.resolvedLabel(label, existingCount: max(0, accounts(for: key.providerID).count - 1))
        guard records[index].label != resolved else { return }
        records[index].label = resolved
        save()
    }

    /// Forgets the account's label and slot. Its credential and snapshot are
    /// the caller's to remove; the registry only owns the roster.
    public func remove(_ key: ProviderAccountKey) {
        let before = records.count
        records.removeAll { $0.key == key }
        guard records.count != before else { return }
        save()
    }

    // MARK: Nonisolated readers (widget, coordinator ordering)

    public nonisolated static func nonisolatedRecords() -> [ProviderAccountRecord] {
        load(from: UserDefaults(suiteName: appGroupID) ?? .standard)
    }

    public nonisolated static func nonisolatedLabel(for key: ProviderAccountKey) -> String? {
        guard !key.isPrimary else { return nil }
        return nonisolatedRecords().first { $0.key == key }?.label
    }

    /// 0 for the primary account, then creation order. Sorting by provider
    /// rank and then this keeps a provider's accounts together, primary on top.
    public nonisolated static func nonisolatedRank(for key: ProviderAccountKey) -> Int {
        rank(for: key, in: nonisolatedRecords())
    }

    public nonisolated static func rank(for key: ProviderAccountKey, in records: [ProviderAccountRecord]) -> Int {
        guard !key.isPrimary else { return 0 }
        let siblings = accounts(for: key.providerID, in: records)
        guard let index = siblings.firstIndex(where: { $0.key == key }) else { return Int.max }
        return index + 1
    }

    // MARK: Private

    private nonisolated static func accounts(
        for providerID: ProviderID,
        in records: [ProviderAccountRecord]
    ) -> [ProviderAccountRecord] {
        records
            .filter { $0.providerID == providerID }
            .sorted { lhs, rhs in
                if lhs.position != rhs.position { return lhs.position < rhs.position }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.slot < rhs.slot
            }
    }

    private nonisolated static func resolvedLabel(_ label: String, existingCount: Int) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Account \(existingCount + 2)" : String(trimmed.prefix(40))
    }

    private nonisolated static func load(from defaults: UserDefaults) -> [ProviderAccountRecord] {
        guard let data = defaults.data(forKey: recordsKey) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([ProviderAccountRecord].self, from: data)) ?? []
        // A record whose provider no longer supports accounts, or whose slot
        // is empty, cannot be addressed and is dropped rather than shown.
        return decoded.filter { $0.providerID.supportsAdditionalAccounts && !$0.slot.isEmpty }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if records.isEmpty {
            defaults.removeObject(forKey: Self.recordsKey)
        } else if let data = try? encoder.encode(records) {
            defaults.set(data, forKey: Self.recordsKey)
        }
        WidgetCenter.shared.reloadAllTimelines()
        objectWillChange.send()
    }
}


// MARK: - ProviderAccountRecord

/// One additional account the user added under a provider. The primary account
/// is deliberately not a record: it needs no label, it always exists, and it is
/// what every install that predates accounts already has.
public struct ProviderAccountRecord: Codable, Hashable, Identifiable {
    public let providerID: ProviderID
    public let slot: String
    public var label: String
    public let createdAt: Date
    /// Insertion order within the provider. Timestamps lose sub-second
    /// precision on the way to disk, so two accounts added in the same second
    /// would otherwise swap places on the next launch.
    public let position: Int

    public init(providerID: ProviderID, slot: String, label: String, createdAt: Date = Date(), position: Int = 0) {
        self.providerID = providerID
        self.slot = ProviderAccountKey.normalizedSlot(slot)
        self.label = label
        self.createdAt = createdAt
        self.position = position
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, slot, label, createdAt, position
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        providerID = try container.decode(ProviderID.self, forKey: .providerID)
        slot = ProviderAccountKey.normalizedSlot(try container.decode(String.self, forKey: .slot))
        label = try container.decode(String.self, forKey: .label)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        position = try container.decodeIfPresent(Int.self, forKey: .position) ?? 0
    }

    public var key: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: slot)
    }

    public var id: String { key.rawValue }
}

