import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - QuotaSnapshot

public struct QuotaSnapshot: Codable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let providerID: ProviderID
    public let displayName: String
    public let planName: String?
    public let windows: [QuotaWindow]
    public let stats: [QuotaStat]
    public let balances: [QuotaBalance]
    public let signals: [QuotaSignal]
    public let events: [UsageEvent]
    public let analyticsBuckets: [UsageAnalyticsBucket]
    public let fetchState: ProviderFetchState
    public let fetchedAt: Date
    /// Provider-reported banked usage-limit resets, when the provider exposes them.
    public let resetCredits: QuotaResetCreditSummary?
    /// Which of the provider's accounts this reading belongs to. Empty for the
    /// primary account, which is also what every snapshot written before
    /// accounts existed decodes to.
    public let accountSlot: String
    /// The user's own name for the account ("Work"). Never an email.
    public let accountLabel: String?
    /// See `ProviderAccountFingerprint`. Nil when the provider exposes no identity.
    public let accountFingerprint: String?
    /// The admin-key API cost report, when the account stores such a key.
    /// Optional so snapshots written before it existed, and older decoders,
    /// are unaffected.
    public let apiUsage: QuotaAPIUsageReport?

    private enum CodingKeys: String, CodingKey {
        case id
        case providerID
        case displayName
        case planName
        case windows
        case stats
        case balances
        case signals
        case events
        case analyticsBuckets
        case fetchState
        case fetchedAt
        case resetCredits
        case accountSlot
        case accountLabel
        case accountFingerprint
        case apiUsage
    }

    public init(
        id: UUID = UUID(),
        providerID: ProviderID,
        displayName: String,
        planName: String? = nil,
        windows: [QuotaWindow] = [],
        stats: [QuotaStat] = [],
        balances: [QuotaBalance] = [],
        signals: [QuotaSignal] = [],
        events: [UsageEvent] = [],
        analyticsBuckets: [UsageAnalyticsBucket] = [],
        fetchState: ProviderFetchState = .success,
        fetchedAt: Date = Date(),
        resetCredits: QuotaResetCreditSummary? = nil,
        accountSlot: String = ProviderAccountKey.primarySlot,
        accountLabel: String? = nil,
        accountFingerprint: String? = nil,
        apiUsage: QuotaAPIUsageReport? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.displayName = displayName
        self.planName = planName
        self.windows = windows
        self.stats = stats
        self.balances = balances
        self.signals = signals
        self.events = events
        self.analyticsBuckets = analyticsBuckets
        self.fetchState = fetchState
        self.fetchedAt = fetchedAt
        self.resetCredits = resetCredits
        self.accountSlot = ProviderAccountKey.normalizedSlot(accountSlot)
        self.accountLabel = accountLabel
        self.accountFingerprint = accountFingerprint
        self.apiUsage = apiUsage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        providerID = try container.decode(ProviderID.self, forKey: .providerID)
        displayName = try container.decode(String.self, forKey: .displayName)
        planName = try container.decodeIfPresent(String.self, forKey: .planName)
        windows = try container.decodeIfPresent([QuotaWindow].self, forKey: .windows) ?? []
        stats = try container.decodeIfPresent([QuotaStat].self, forKey: .stats) ?? []
        balances = try container.decodeIfPresent([QuotaBalance].self, forKey: .balances) ?? []
        signals = try container.decodeIfPresent([QuotaSignal].self, forKey: .signals) ?? []
        events = try container.decodeIfPresent([UsageEvent].self, forKey: .events) ?? []
        analyticsBuckets = try container.decodeIfPresent([UsageAnalyticsBucket].self, forKey: .analyticsBuckets) ?? []

        // Resilient fetchState decoding
        if let stateString = try? container.decode(String.self, forKey: .fetchState) {
            fetchState = ProviderFetchState(rawValue: stateString) ?? .success
        } else {
            // Fallback for old associated-value format or missing key
            fetchState = .success
        }

        fetchedAt = try container.decodeIfPresent(Date.self, forKey: .fetchedAt) ?? Date()
        resetCredits = try? container.decodeIfPresent(QuotaResetCreditSummary.self, forKey: .resetCredits)
        // Snapshots written before accounts existed carry none of these and
        // are, by definition, the primary account's.
        accountSlot = ProviderAccountKey.normalizedSlot(
            (try? container.decodeIfPresent(String.self, forKey: .accountSlot)) ?? ProviderAccountKey.primarySlot
        )
        accountLabel = try? container.decodeIfPresent(String.self, forKey: .accountLabel)
        accountFingerprint = try? container.decodeIfPresent(String.self, forKey: .accountFingerprint)
        apiUsage = (try? container.decodeIfPresent(QuotaAPIUsageReport.self, forKey: .apiUsage)) ?? nil
    }
}

