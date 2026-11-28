import Foundation



/// An exact API-equivalent has equal bounds; a range is never presented as one figure.

// MARK: - ModelRate

nonisolated struct ModelRate: Identifiable, Decodable {
    var provider: String
    var model: String
    var input: Double
    var output: Double
    var cached: Double?
    var threshold: Double?
    var longInput: Double?
    var longOutput: Double?
    var longCached: Double?
    var url: String
    var status: ModelPricingStatus
    var notes: String?
    var context: Int?
    var id: String { "\(provider)/\(model)" }
    var isLocalInference: Bool { url.hasPrefix("local://") }

    /// Exact API-equivalent for one call, or nil when its split or tier is unknown.
    func estimate(_ tokens: ModelTokenCounts) -> Double? {
        guard let cost = costRange(tokens, calls: 1), cost.exact else { return nil }
        return cost.low
    }

    /// API-equivalent bounds for one record. A single call's prompt selects its tier;
    /// several (or an unreported number of) calls prove only the base tier, and only
    /// while their combined prompt stays below the threshold. Unsplit tokens span the
    /// cheapest to the dearest category. The bounds meet whenever the record is exact.
    func costRange(_ tokens: ModelTokenCounts, calls: Int) -> ModelCostRange? {
        guard tokens.isValid, !isLocalInference, status == .estimated || status == .free else { return nil }
        let base = Tier(input: input, cached: cached ?? input, output: output)
        var tiers = [base]
        if let threshold {
            let longInputRate = longInput ?? input
            let long = Tier(input: longInputRate, cached: longCached ?? cached ?? longInputRate, output: longOutput ?? output)
            if calls == 1 && tokens.prompt >= threshold { tiers = [long] }
            else if tokens.prompt + tokens.unsplit >= threshold { tiers = [base, long] }
        }
        if tiers.count == 1 && tokens.unsplit == 0 {
            let cost = tiers[0].cost(tokens)
            return ModelCostRange(low: cost, high: cost, exact: true)
        }
        let floor = Tier(input: tiers.map(\.input).min()!, cached: tiers.map(\.cached).min()!, output: tiers.map(\.output).min()!)
        let ceiling = Tier(input: tiers.map(\.input).max()!, cached: tiers.map(\.cached).max()!, output: tiers.map(\.output).max()!)
        let low = floor.cost(tokens) + tokens.unsplit * min(floor.input, floor.cached, floor.output) / 1_000_000
        let high = ceiling.cost(tokens) + tokens.unsplit * max(ceiling.input, ceiling.cached, ceiling.output) / 1_000_000
        return ModelCostRange(low: low, high: high, exact: low == high)
    }

    private struct Tier {
        var input: Double, cached: Double, output: Double
        // TaskWraith's API-equivalent convention: cache creation uses input rate.
        func cost(_ tokens: ModelTokenCounts) -> Double {
            ((tokens.input + tokens.cacheWrite) * input + tokens.cacheRead * cached + tokens.output * output) / 1_000_000
        }
    }
}

