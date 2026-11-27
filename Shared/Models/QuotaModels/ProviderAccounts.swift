import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Provider Accounts

/// One account of one provider.
///
/// The primary account *is* the provider: every credential, snapshot and
/// setting written before accounts existed belongs to it, and its key's
/// `rawValue` is the bare provider raw value, so nothing stored on disk had to
/// move. Additional accounts get an opaque slot and a user-chosen label kept in
/// `ProviderAccountRegistry`. Slots are identity, labels are presentation:
/// renaming "Work" to "Client" must not orphan its credential.
public struct ProviderAccountKey: Hashable, Codable, CustomStringConvertible {
    public static let primarySlot = ""
    public static let slotSeparator: Character = "#"

    public let providerID: ProviderID
    public let slot: String

    public init(providerID: ProviderID, slot: String = ProviderAccountKey.primarySlot) {
        self.providerID = providerID
        self.slot = Self.normalizedSlot(slot)
    }

    public static func primary(_ providerID: ProviderID) -> ProviderAccountKey {
        ProviderAccountKey(providerID: providerID)
    }

    public var isPrimary: Bool { slot.isEmpty }

    /// "claude" for the primary account, "claude#k7f2q1" for a secondary one.
    /// Used wherever a provider raw value used to be a storage key, so the
    /// primary account keeps reading and writing exactly what it always did.
    public var rawValue: String {
        isPrimary ? providerID.rawValue : "\(providerID.rawValue)\(Self.slotSeparator)\(slot)"
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(
            separator: Self.slotSeparator,
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard let first = parts.first, let providerID = ProviderID(rawValue: String(first)) else {
            return nil
        }
        let slot = parts.count > 1 ? String(parts[1]) : Self.primarySlot
        guard slot == Self.normalizedSlot(slot), parts.count == 1 || !slot.isEmpty else {
            return nil
        }
        self.init(providerID: providerID, slot: slot)
    }

    public var description: String { rawValue }

    /// Slots are short, lower-case and free of the separator so they can sit
    /// inside a keychain account name, a CloudKit record name or a defaults key.
    public static func normalizedSlot(_ slot: String) -> String {
        String(slot.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16))
    }

    /// A fresh slot for a new account. Six base-36 characters is plenty for a
    /// handful of accounts per provider and stays readable in a keychain list.
    public static func makeSlot() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<6).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }
}

/// Opaque identity of the account behind a reading, for noticing that the same
/// slot now holds a different account. Hashed so a stored snapshot never carries
/// an email, organisation name or account UUID.
public enum ProviderAccountFingerprint {
    public static func make(providerID: ProviderID, components: [String]) -> String? {
        let cleaned = components
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let material = ([providerID.rawValue] + cleaned).joined(separator: "|")
        let digest = SHA256.hash(data: Data(material.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Whether a change of fingerprint between two readings of the same slot
    /// means a different account is now signed in. Either side missing is not
    /// evidence of anything: providers that expose no identity never gate.
    public static func indicatesAccountChange(previous: String?, current: String?) -> Bool {
        guard let previous, let current, !previous.isEmpty, !current.isEmpty else { return false }
        return previous != current
    }
}

public extension ProviderID {
    /// Whether more than one account of this provider can be tracked side by
    /// side. A local desktop cache (ChatGPT) is one install, one account; the
    /// telemetry and heatmap pseudo-providers are not accounts at all.
    var supportsAdditionalAccounts: Bool {
        switch self {
        case .chatgpt, .codexTelemetry, .heatmap:
            return false
        default:
            return isUserFacingInProviderLists
        }
    }
}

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

    public var accountKey: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: accountSlot)
    }

    public var isPrimaryAccount: Bool { accountSlot.isEmpty }

    /// The label to show beside the provider name, when there is one to show.
    public var accountBadgeText: String? {
        guard let accountLabel else { return nil }
        let trimmed = accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// "Claude Code · Work" for a labelled account, else the plain display name.
    /// For single-line contexts (widget rows, menu bar, notifications).
    public var accountDisplayName: String {
        guard let badge = accountBadgeText else { return displayName }
        return "\(displayName) · \(badge)"
    }

    /// The same reading filed under an account. The coordinator stamps every
    /// snapshot it stores with the slot it scheduled, so a provider client that
    /// knows nothing about accounts still lands in the right place.
    public func withAccount(
        slot: String,
        label: String?,
        fingerprint: String?
    ) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: slot,
            accountLabel: label,
            accountFingerprint: fingerprint,
            apiUsage: apiUsage
        )
    }

    public var displayPlanName: String? {
        guard let name = planName, !name.isEmpty else { return nil }
        
        let parts = name.components(separatedBy: " / ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased() != "free" }
        
        let cleaned = parts.joined(separator: " / ")
        return cleaned.isEmpty ? nil : cleaned
    }

    public var statsSectionTitle: String? {
        if stats.isEmpty { return nil }

        if providerID == .openai {
            return "Token Usage"
        }

        if providerID == .openaiAPI {
            return "API Usage"
        }

        if providerID == .codexTelemetry {
            return "Telemetry"
        }

        if providerID == .chatgpt {
            return "Local Activity"
        }

        if providerID == .devin {
            return "Plan & Workspace Metadata"
        }

        if providerID == .claude {
            return "Usage & Local Metadata"
        }

        if providerID == .cursor {
            return "Usage & Local Metadata"
        }

        if providerID == .gemini {
            return "CLI Session & Tokens"
        }

        if providerID == .kimi {
            return "Membership Metadata"
        }

        if providerID == .mistral {
            return "Spend & Local Usage"
        }

        if providerID == .deepseek || providerID == .cerebras || providerID == .meta {
            return "Local Spend Estimate"
        }

        if providerID == .ollama {
            return "Usage & Cloud Quota"
        }

        return "Periodic Usage"
    }

    public var balancesSectionTitle: String? {
        if [.grok, .minimax, .claude].contains(providerID), usageCredits != nil {
            return "Usage Credits"
        }
        if balances.isEmpty, apiUsage != nil { return "Usage Credits" }
        guard !balances.isEmpty else { return nil }
        if providerID == .openai { return "Credits / Balance" }
        if providerID == .openaiAPI { return "API Costs" }
        if providerID == .kimi { return "Membership Quota" }
        if providerID == .deepseek || providerID == .cerebras || providerID == .meta { return "Credit Balance" }
        return "Extra Balance / Credits"
    }

    public var hasContent: Bool {
        !windows.isEmpty || !stats.isEmpty || !balances.isEmpty || !signals.isEmpty || !events.isEmpty
            || !analyticsBuckets.isEmpty
    }

    public var summaryWindows: [QuotaWindow] {
        guard providerID == .gemini else { return windows }

        var selected: [QuotaWindow] = []
        var selectedIDs = Set<UUID>()

        func normalized(_ label: String) -> String {
            label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        func appendPreferred(exactLabel: String, fallbackMatches: (String) -> Bool) {
            if let exact = windows.first(where: { normalized($0.label) == normalized(exactLabel) }),
               selectedIDs.insert(exact.id).inserted {
                selected.append(exact)
                return
            }

            if let fallback = windows.first(where: { window in
                !selectedIDs.contains(window.id) && fallbackMatches(normalized(window.label))
            }) {
                selectedIDs.insert(fallback.id)
                selected.append(fallback)
            }
        }

        appendPreferred(exactLabel: "Pro 3.1 (preview)") { label in
            label.contains("pro") && !label.contains("flash")
        }
        appendPreferred(exactLabel: "Flash 3 (preview)") { label in
            label.contains("flash") && !label.contains("flash lite") && !label.contains("flash-lite")
        }
        appendPreferred(exactLabel: "Flash Lite 3.1 (preview)") { label in
            label.contains("flash lite") || label.contains("flash-lite")
        }

        return selected.isEmpty ? Array(windows.prefix(3)) : selected
    }

    /// Antigravity's independent model allowances must remain visible even
    /// when its shared Gemini and third-party windows already fill four rows.
    public var compactSummaryWindows: [QuotaWindow] {
        providerID == .antigravity ? summaryWindows : Array(summaryWindows.prefix(4))
    }

    public var primaryWindow: QuotaWindow? {
        windows.first
    }

    public func withSignals(_ newSignals: [QuotaSignal]) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: newSignals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }

    /// Unions the signals a provider attached to this snapshot with signals
    /// the app's own cross-snapshot detector derived for the same provider.
    ///
    /// The two sources describe different things and both are legitimate: a
    /// provider signal reports something about the fetch that produced *this*
    /// snapshot (a stale local cache, a plan notice), while a detected signal
    /// reports a change observed *between* fetches. `withSignals` replaces,
    /// which silently discarded everything the provider supplied, so callers
    /// holding both lists must use this instead.
    ///
    /// Provider signals keep their original order and come first; detected
    /// signals are appended in the order given. A detected signal matching a
    /// provider signal on kind, window label, title and message is dropped as
    /// a duplicate — `QuotaSignal` is `Hashable` but carries a fresh `id` and
    /// its own `detectedAt`, so identity has to be compared on content.
    public func mergingSignals(_ detectedSignals: [QuotaSignal]) -> QuotaSnapshot {
        guard !detectedSignals.isEmpty else { return self }
        guard !signals.isEmpty else { return withSignals(detectedSignals) }

        var identities = Set(signals.map(QuotaSignalIdentity.init))
        var combined = signals
        for signal in detectedSignals where identities.insert(QuotaSignalIdentity(signal)).inserted {
            combined.append(signal)
        }

        return withSignals(combined)
    }

    public func withWindows(_ newWindows: [QuotaWindow]) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: newWindows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }

    public func withEvents(_ newEvents: [UsageEvent]) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: newEvents,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }

    /// The same reading with the admin-key API cost report attached (or
    /// cleared). Everything the provider reported is untouched.
    public func withAPIUsage(_ report: QuotaAPIUsageReport?) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: report
        )
    }

    public func withResetCredits(_ credits: QuotaResetCreditSummary?) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id,
            providerID: providerID,
            displayName: displayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            analyticsBuckets: analyticsBuckets,
            fetchState: fetchState,
            fetchedAt: fetchedAt,
            resetCredits: credits,
            accountSlot: accountSlot,
            accountLabel: accountLabel,
            accountFingerprint: accountFingerprint,
            apiUsage: apiUsage
        )
    }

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

