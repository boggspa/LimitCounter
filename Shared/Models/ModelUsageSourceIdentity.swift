import Foundation





/// Local-only normalized record. IDs are one-way hashes; no prompts, paths or credentials.

// MARK: - ModelUsageSourceIdentity

/// Attribution for archive sources on every surface (dashboard, heatmap, iPhone).
/// A source that spans providers, or one this build does not know, claims none
/// rather than borrowing another provider's identity.
nonisolated enum ModelUsageSourceIdentity {
    static func host(_ source: String) -> ProviderID? {
        if let provider = hubProvider(source) { return hubHost(provider) }
        switch source {
        case "antigravity": return .antigravity
        case "codex": return .openai
        case "claude": return .claude
        case "grok": return .grok
        case "gemini": return .gemini
        case "kimi": return .kimi
        case "mistral": return .mistral
        default: return nil
        }
    }

    /// A Provider Hub source: `hub:codex`, `hub:codex:k3f9x1` for a Limit
    /// Counter account slot, or `hub:codex:media` for a Hub account this app
    /// does not track. The provider is the part between `hub:` and the next colon.
    static func hubProvider(_ source: String) -> String? {
        guard source.hasPrefix("hub:") else { return nil }
        let provider = source.dropFirst(4).split(separator: ":").first.map(String.init) ?? ""
        return provider.isEmpty ? nil : provider
    }

    /// The account a Hub source names, if it names one.
    static func hubAccount(_ source: String) -> String? {
        guard let provider = hubProvider(source) else { return nil }
        let parts = source.dropFirst(4).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return nil }
        let account = parts[1]
        return account.isEmpty ? nil : account
    }

    /// Whether a source is Provider Hub's usage ledger rather than a local log.
    static func isHub(_ source: String) -> Bool { hubProvider(source) != nil }

    /// The Limit Counter provider a Hub provider name stands for.
    static func hubHost(_ provider: String) -> ProviderID? {
        switch provider {
        case "codex": return .openai
        case "claude": return .claude
        case "gemini": return .gemini
        case "grok": return .grok
        case "kimi": return .kimi
        case "mistral": return .mistral
        case "antigravity": return .antigravity
        case "minimax": return .minimax
        case "deepseek": return .deepseek
        case "cerebras": return .cerebras
        case "ollama": return .ollama
        case "openrouter": return .openrouter
        case "qwen": return .qwen
        case "mimo": return .mimo
        case "meta": return .meta
        case "cursor": return .cursor
        case "x": return .x
        case "devin": return .devin
        case "openai": return .openaiAPI
        default: return nil
        }
    }

    static func title(_ source: String) -> String {
        if let provider = hubProvider(source) {
            let host = hubHost(provider)
            let name = host?.displayName ?? provider.capitalized
            if let account = hubAccount(source) { return "Hub · \(name) · \(account)" }
            return "Hub · \(name)"
        }
        switch source {
        case "antigravity": return "Antigravity Desktop"
        case "codex": return "Codex local"
        case "claude": return "Claude Code local"
        case "grok": return "Grok CLI local"
        case "gemini": return "Gemini CLI local"
        case "kimi": return "Kimi CLI local"
        case "mistral": return "Mistral Vibe local"
        case "taskwraith": return "TaskWraith runs"
        default: return source
        }
    }

    static func detail(_ source: String, files: Int) -> String {
        if isHub(source) {
            return "\(files) Provider Hub requests · permanent usage ledger"
        }
        switch source {
        case "codex", "claude": return "\(files) logs · request deduplication · up to 366 days"
        case "taskwraith": return "\(files) files · private Codex and Kimi transcripts · other runs where no provider log reaches"
        case "antigravity": return "\(files) transcripts · timestamped model steps · up to 366 days"
        case "mistral": return "\(files) sessions · initial totals at session start · later measured increases at update time"
        default: return "\(files) CLI logs · provider-reported tokens · up to 366 days"
        }
    }

    /// The quota-card host whose total-only event copy a request ledger replaces on
    /// the activity heatmap. Other ledgers overlap cards in ways a swap would lose.
    static func replacedSnapshotHost(_ source: String) -> ProviderID? {
        switch source {
        case "codex": return .openai
        case "claude": return .claude
        default: return nil
        }
    }
}

