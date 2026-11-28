import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit

// MARK: - QuotaSnapshot (extension)

extension QuotaSnapshot {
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
}

#endif
