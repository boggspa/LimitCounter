import Foundation
import CryptoKit





// MARK: - CloudAlertPayload

public struct CloudAlertPayload: Codable, Hashable {
    public let providerID: ProviderID
    public let title: String
    public let body: String
    public let signature: String
    public let createdAt: Date
    public let windowLabel: String?
    public let kind: CloudAlertKind
    /// Finer reset classification carried alongside `kind`; nil for alerts
    /// published by builds that predate it.
    public let resetKind: QuotaResetKind?
    /// Which account of the provider the alert is about. Empty (the primary)
    /// for alerts published before accounts existed.
    public let accountSlot: String
    public let accountLabel: String?

    public nonisolated init(
        providerID: ProviderID,
        title: String,
        body: String,
        signature: String,
        createdAt: Date,
        windowLabel: String?,
        kind: CloudAlertKind,
        resetKind: QuotaResetKind? = nil,
        accountSlot: String = ProviderAccountKey.primarySlot,
        accountLabel: String? = nil
    ) {
        self.providerID = providerID
        self.title = title
        self.body = body
        self.signature = signature
        self.createdAt = createdAt
        self.windowLabel = windowLabel
        self.kind = kind
        self.resetKind = resetKind
        self.accountSlot = ProviderAccountKey.normalizedSlot(accountSlot)
        self.accountLabel = accountLabel
    }

    public nonisolated var accountKey: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: accountSlot)
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, title, body, signature, createdAt, windowLabel, kind, resetKind
        case accountSlot, accountLabel
    }

    public nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        providerID = try container.decode(ProviderID.self, forKey: .providerID)
        title = try container.decode(String.self, forKey: .title)
        body = try container.decode(String.self, forKey: .body)
        signature = try container.decode(String.self, forKey: .signature)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        windowLabel = try container.decodeIfPresent(String.self, forKey: .windowLabel)
        kind = try container.decode(CloudAlertKind.self, forKey: .kind)
        resetKind = try container.decodeIfPresent(QuotaResetKind.self, forKey: .resetKind)
        accountSlot = ProviderAccountKey.normalizedSlot(
            try container.decodeIfPresent(String.self, forKey: .accountSlot) ?? ProviderAccountKey.primarySlot
        )
        accountLabel = try container.decodeIfPresent(String.self, forKey: .accountLabel)
    }

    /// Whether the alert earns a banner and a notification. A banked reset the
    /// user redeemed themselves is recorded in reset history but needs no
    /// interruption: they pressed the button.
    public nonisolated var isAnnounceable: Bool {
        guard kind.isAnnounceable else { return false }
        return resetKind != .bankedRedeemed
    }

    /// Availability is current state, not permanent history. Do not revive an
    /// old CloudKit notice after the matching account has used its banked reset.
    public nonisolated func isRelevant(to snapshots: [QuotaSnapshot]) -> Bool {
        guard kind == .resetAvailable || resetKind == .bankedAvailable else { return true }
        guard let snapshot = snapshots.first(where: { $0.accountKey == accountKey }) else { return false }
        let parts = Self.baseCloudSignature(signature).split(separator: "|", omittingEmptySubsequences: false)
        let observedAt = parts.count > 3 ? Double(parts[3]).map(Date.init(timeIntervalSince1970:)) ?? createdAt : createdAt
        // Signatures intentionally use seconds so JSON cache round trips do
        // not mint new identities. Retain subsecond ordering while the live
        // signal is present, including use+grant in one refresh.
        let exactObservation = snapshot.signals.first {
            $0.resetKind == .bankedAvailable && Int($0.detectedAt.timeIntervalSince1970) == Int(observedAt.timeIntervalSince1970)
        }?.detectedAt ?? observedAt
        return Self.bankedAvailabilityIsCurrent(in: snapshot, announcedAt: exactObservation)
    }

    public nonisolated static func bankedAvailabilityIsCurrent(in snapshot: QuotaSnapshot, announcedAt: Date) -> Bool {
        guard snapshot.fetchState.isHealthy,
              let summary = snapshot.resetCredits, summary.availableCount > 0 else { return false }
        let usedAt = summary.history.filter { $0.kind == .used }.map(\.occurredAt).max()
        let redemptionAt = snapshot.signals.filter { $0.resetKind == .bankedRedeemed }.map(\.detectedAt).max()
        guard let latestUse = [usedAt, redemptionAt].compactMap({ $0 }).max(), latestUse >= announcedAt else { return true }
        // A use and replacement can arrive in one observation. Its redemption
        // signals share the fetch time, but provider history proves the order.
        guard let usedAt, let grantedAt = summary.history.filter({ $0.kind == .granted }).map(\.occurredAt).max() else { return false }
        return grantedAt > usedAt && grantedAt <= announcedAt && latestUse <= announcedAt
    }

    /// Short badge text for the toast and the notification subtitle.
    public nonisolated var badgeTitle: String {
        if let resetKind {
            return resetKind.title
        }
        switch kind {
        case .scheduledReset:
            return "Quota reset"
        case .unexpectedRecovery:
            return "Early quota reset"
        case .resetAvailable:
            return "Reset available"
        case .threshold:
            return "Limit"
        case .error:
            return "Sync"
        }
    }
}

