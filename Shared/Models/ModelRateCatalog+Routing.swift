import Foundation




nonisolated extension ModelRateCatalog {

    static let rateIndices = Dictionary(rates.enumerated().map {
        ("\($0.element.provider)/\($0.element.model)", $0.offset)
    }, uniquingKeysWith: { first, _ in first })
    static let routeAliases: [String: (String, String)] = [
        "claude/fable": ("claude", "claude-fable-5-1"),
        "claude/opus": ("claude", "claude-opus-5-5"),
        "claude/sonnet": ("claude", "claude-sonnet-5"),
        "kimi/kimi-for-coding": ("kimi", "kimi-k2.8-preview"),
        "kimi/kimi-for-coding-highspeed": ("kimi", "kimi-k2.7-code-highspeed"),
        "kimi/k3": ("kimi", "kimi-k3")
    ]
    /// Exact wire ids a provider's own CLI logs. The Grok Build CLI writes `-build`
    /// ids for the models TaskWraith records, for the same runs, as grok-4.6/4.7;
    /// Kimi Code logs its route aliases, mapped as TaskWraith's `kimiCostRateModel`.
    static let nativeAliases: [String: String] = [
        "grok/grok-4.6-build": "grok-4.6",
        "grok/grok-4.7-build": "grok-4.7",
        "kimi/kimi-code/kimi-for-coding": "kimi-k2.8-preview",
        "kimi/kimi-code/kimi-for-coding-highspeed": "kimi-k2.7-code-highspeed",
        "kimi/kimi-code/k3": "kimi-k3",
        "kimi/kimi-code/k3-256k": "kimi-k3-256k",
        "antigravity/gemini-4-argon-low": "gemini-4-argon",
        "antigravity/gemini-4-argon-medium": "gemini-4-argon",
        "antigravity/gemini-4-argon-high": "gemini-4-argon"
    ]
    static let routedProviders = [
        "codex": "codex", "openai": "codex", "claude": "claude", "anthropic": "claude",
        "grok": "grok", "xai": "grok", "cursor": "cursor", "gemini": "gemini",
        "google": "gemini", "kimi": "kimi", "moonshot": "kimi", "mistral": "mistral",
        "muse": "muse", "meta": "muse", "antigravity": "antigravity", "ollama": "ollama",
        "pi": "pi"
    ]
    static func exactRate(provider: String, model: String) -> ModelRate? {
        if let index = rateIndices["\(provider)/\(model)"] { return rates[index] }
        // Vendor date suffixes preserve a concrete model identity.
        if model.count > 9, model.suffix(9).first == "-", model.suffix(8).allSatisfy(\.isNumber) {
            if let index = rateIndices["\(provider)/\(model.dropLast(9))"] { return rates[index] }
        }
        return nil
    }
}
