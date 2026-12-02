import Foundation




nonisolated extension ModelRateCatalog {

    static func resolve(source: String, model: String) -> ModelRate? {
        let name = model.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // A Provider Hub source names the provider it served: "hub:codex:k3f9x1".
        let provider = source == "openaiAPI" || source == "openai" ? "codex"
            : ModelUsageSourceIdentity.hubProvider(source) ?? source
        if let exact = exactRate(provider: provider, model: name) { return exact }
        if let alias = nativeAliases["\(provider)/\(name)"] { return exactRate(provider: provider, model: alias) }

        // TaskWraith also catalogs some routed providers under Pi using the full
        // namespace. Match those exact rows before interpreting the route itself.
        if let routed = exactRate(provider: "pi", model: name) { return routed }
        if let alias = routeAliases[name] { return exactRate(provider: alias.0, model: alias.1) }
        if let alias = nativeAliases[name], let slash = name.firstIndex(of: "/") {
            return exactRate(provider: String(name[..<slash]), model: alias)
        }

        // Only explicit Provider Hub namespaces may redirect pricing away from
        // the host app. An unfamiliar route remains unpriced.
        if let slash = name.firstIndex(of: "/"),
           let routedProvider = routedProviders[String(name[..<slash])] {
            let routedModel = String(name[name.index(after: slash)...])
            return exactRate(provider: routedProvider, model: routedModel)
        }
        return nil
    }
    static func estimate(source: String, model: String, tokens: ModelTokenCounts) -> Double? {
        resolve(source: source, model: model)?.estimate(tokens)
    }
    static func costRange(source: String, model: String, tokens: ModelTokenCounts, calls: Int) -> ModelCostRange? {
        resolve(source: source, model: model)?.costRange(tokens, calls: calls)
    }
    /// Content fingerprint of every row and mapping, so a rate edit without a date
    /// bump still invalidates cached rollups and republishes the archive.
    static let fingerprint = fingerprint(of: rates)

    static func fingerprint(of rates: [ModelRate]) -> String {
        var lines = rates.map { rate in
            [rate.provider, rate.model, "\(rate.input)", "\(rate.output)", "\(rate.cached ?? -1)", "\(rate.threshold ?? -1)",
             "\(rate.longInput ?? -1)", "\(rate.longOutput ?? -1)", "\(rate.longCached ?? -1)", rate.status.rawValue, rate.url]
                .joined(separator: "|")
        }
        lines += routeAliases.map { "alias|\($0.key)|\($0.value.0)|\($0.value.1)" }.sorted()
        lines += nativeAliases.map { "native|\($0.key)|\($0.value)" }.sorted()
        lines += routedProviders.map { "route|\($0.key)|\($0.value)" }.sorted()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in lines.joined(separator: "\n").utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}
