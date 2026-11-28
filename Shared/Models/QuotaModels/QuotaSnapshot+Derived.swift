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
}

#endif
