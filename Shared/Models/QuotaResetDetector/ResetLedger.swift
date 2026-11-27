import Combine
import Foundation

// MARK: - Reset ledger

public enum QuotaResetEventSource: String, Codable, Hashable {
    /// Derived by comparing successive meter readings.
    case inferred
    /// Stated by the provider (a consumed reset credit, a history entry).
    case providerReported
}

/// One usage-limit reset the app is confident happened, kept in a rolling
/// ledger so cards can count them and the provider detail view can list them.
public struct QuotaResetEvent: Codable, Identifiable, Equatable, Hashable {
    public let id: String
    public let providerID: ProviderID
    /// Which account of the provider reset. Empty (the primary) for events
    /// recorded before accounts existed.
    public let accountSlot: String
    public let windowLabel: String?
    public let kind: QuotaResetKind
    public let occurredAt: Date
    public let fromFraction: Double?
    public let toFraction: Double?
    public let previousResetDate: Date?
    public let newResetDate: Date?
    public let confidence: Double
    public let source: QuotaResetEventSource
    public let summary: String

    public init(
        id: String,
        providerID: ProviderID,
        accountSlot: String = ProviderAccountKey.primarySlot,
        windowLabel: String?,
        kind: QuotaResetKind,
        occurredAt: Date,
        fromFraction: Double? = nil,
        toFraction: Double? = nil,
        previousResetDate: Date? = nil,
        newResetDate: Date? = nil,
        confidence: Double,
        source: QuotaResetEventSource,
        summary: String
    ) {
        self.id = id
        self.providerID = providerID
        self.accountSlot = ProviderAccountKey.normalizedSlot(accountSlot)
        self.windowLabel = windowLabel
        self.kind = kind
        self.occurredAt = occurredAt
        self.fromFraction = fromFraction
        self.toFraction = toFraction
        self.previousResetDate = previousResetDate
        self.newResetDate = newResetDate
        self.confidence = confidence
        self.source = source
        self.summary = summary
    }

    public var accountKey: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: accountSlot)
    }

    private enum CodingKeys: String, CodingKey {
        case id, providerID, accountSlot, windowLabel, kind, occurredAt
        case fromFraction, toFraction, previousResetDate, newResetDate
        case confidence, source, summary
    }

    /// Ledger entries written before accounts existed have no slot and belong
    /// to the primary account.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        providerID = try container.decode(ProviderID.self, forKey: .providerID)
        accountSlot = ProviderAccountKey.normalizedSlot(
            try container.decodeIfPresent(String.self, forKey: .accountSlot) ?? ProviderAccountKey.primarySlot
        )
        windowLabel = try container.decodeIfPresent(String.self, forKey: .windowLabel)
        kind = try container.decode(QuotaResetKind.self, forKey: .kind)
        occurredAt = try container.decode(Date.self, forKey: .occurredAt)
        fromFraction = try container.decodeIfPresent(Double.self, forKey: .fromFraction)
        toFraction = try container.decodeIfPresent(Double.self, forKey: .toFraction)
        previousResetDate = try container.decodeIfPresent(Date.self, forKey: .previousResetDate)
        newResetDate = try container.decodeIfPresent(Date.self, forKey: .newResetDate)
        confidence = try container.decode(Double.self, forKey: .confidence)
        source = try container.decode(QuotaResetEventSource.self, forKey: .source)
        summary = try container.decode(String.self, forKey: .summary)
    }
}

/// Historical reset signals can stay on a card for a while, but availability
/// is current state: replaying it after redemption would offer a spent reset.
enum QuotaResetSignalRetention {
    static func merging(_ detected: [QuotaSignal], with previous: [QuotaSignal]) -> [QuotaSignal] {
        var merged = previous.filter { $0.resetKind != .bankedAvailable }
        for signal in detected {
            merged.removeAll {
                $0.kind == signal.kind
                    && $0.windowLabel == signal.windowLabel
                    && $0.resetKind == signal.resetKind
            }
            merged.append(signal)
        }
        return merged.sorted { $0.detectedAt > $1.detectedAt }
    }
}

