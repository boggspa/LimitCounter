import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Cloud snapshot transport

/// One atomic provider roster in the existing CloudKit `payloadData` field.
/// The primary snapshot stays at the JSON root so older viewers can read it.
/// A present, empty additionalAccounts list explicitly removes secondaries;
/// legacy primary-only payloads cannot make that assertion.
extension CloudSnapshotPayload {

    struct IdentityCheckedSnapshot: Decodable {
        let snapshot: QuotaSnapshot
        private enum CodingKeys: String, CodingKey { case accountSlot }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.accountSlot) {
                let slot = try container.decode(String.self, forKey: .accountSlot)
                guard slot == ProviderAccountKey.normalizedSlot(slot) else { throw PayloadError.invalidRoster }
            }
            snapshot = try QuotaSnapshot(from: decoder)
        }
    }

    public init(snapshots: [QuotaSnapshot]) throws {
        guard let first = snapshots.first else { throw PayloadError.invalidRoster }
        let primaries = snapshots.filter(\.isPrimaryAccount)
        guard primaries.count <= 1 else { throw PayloadError.invalidRoster }
        primary = primaries.first ?? QuotaSnapshot(
            providerID: first.providerID, displayName: first.providerID.snapshotDisplayName,
            fetchState: .notConfigured, fetchedAt: first.fetchedAt
        )
        additionalAccounts = snapshots.filter { !$0.isPrimaryAccount }
        try validate(providerID: first.providerID)
    }

    public init(from decoder: Decoder) throws {
        primary = try IdentityCheckedSnapshot(from: decoder).snapshot
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.accountPayloadVersion) {
            guard try container.decode(Int.self, forKey: .accountPayloadVersion) == Self.currentVersion else {
                throw PayloadError.unsupportedVersion
            }
            additionalAccounts = try container.decode([IdentityCheckedSnapshot].self, forKey: .additionalAccounts).map(\.snapshot)
        } else {
            guard !container.contains(.additionalAccounts) else { throw PayloadError.invalidRoster }
            additionalAccounts = nil
        }
        try validate(providerID: primary.providerID)
    }
    enum CodingKeys: String, CodingKey {
        case accountPayloadVersion, additionalAccounts
    }
    public func encode(to encoder: Encoder) throws {
        try primary.encode(to: encoder)
        if let additionalAccounts {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(Self.currentVersion, forKey: .accountPayloadVersion)
            try container.encode(additionalAccounts, forKey: .additionalAccounts)
        }
    }
    public func validate(providerID: ProviderID) throws {
        guard primary.providerID == providerID, primary.isPrimaryAccount,
              snapshots.allSatisfy({ $0.providerID == providerID }),
              additionalAccounts?.allSatisfy({ !$0.isPrimaryAccount }) != false,
              Set(snapshots.map(\.accountKey)).count == snapshots.count else {
            throw PayloadError.invalidRoster
        }
    }
    /// Limit the entire provider bundle, retaining every account and all live
    /// status, balances and banked resets when activity history is trimmed.
    public func encoded(maxBytes: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        if data.count <= maxBytes { return data }
        let compact = try Self(snapshots: snapshots.map {
            Self.replacingActivity(in: $0, events: [], analyticsBuckets: [])
        })
        let compactData = try encoder.encode(compact)
        guard compactData.count <= maxBytes else { throw PayloadError.tooLarge }
        return compactData
    }
    static func fetchStateSignature(_ fetchState: ProviderFetchState) -> String {
        switch fetchState {
        case .success:
            return "success"
        case .error:
            return "error"
        case .notConfigured:
            return "notConfigured"
        }
    }
    static func formatMetric(_ value: Double) -> String {
        String(format: "%.6f", value)
    }
}
