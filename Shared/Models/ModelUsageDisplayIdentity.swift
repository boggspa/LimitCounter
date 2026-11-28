import Foundation



















// MARK: - ModelUsageDisplayIdentity

/// Presentation only: the TaskWraith hue class of the brand behind a record, the way
/// TaskWraith's model catalogue presents it. Deduplication, pricing and accounting keep
/// the original source and model.
nonisolated enum ModelUsageDisplayIdentity {
    static func provider(model: String?, source: String) -> String {
        let host = TaskWraithBranding.runtimeProvider(forSource: source.split(separator: ":", maxSplits: 1).first.map(String.init) ?? source)
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return host }
        // A routed id leads with its runtime provider (`pi/…`, `ollama/…`, `claude/…`) or,
        // through a Provider Hub, with a Pi upstream (`openrouter/stealth/…`, `qwen-token-plan/…`).
        if let slash = model.firstIndex(of: "/") {
            let namespace = model[..<slash].lowercased()
            if TaskWraithBranding.runtimeProviders.contains(namespace) {
                return TaskWraithBranding.hueClass(provider: namespace, model: String(model[model.index(after: slash)...]))
            }
            if let hue = TaskWraithBranding.piUpstreamHueClass(model) { return hue }
            if let hue = TaskWraithBranding.routeAliases[namespace] { return hue }
        }
        return TaskWraithBranding.hueClass(provider: host, model: model)
    }

    static func dominant(in rows: [ModelUsageRollup]) -> String? {
        var weights: [String: Double] = [:]
        for row in rows {
            weights[provider(model: row.model, source: row.source), default: 0] += row.tokens.total
        }
        return weights.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.first?.key
    }
}

