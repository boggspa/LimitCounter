import Foundation









/// Short keys keep a year of rows compact. Fields added in schema 2 are omitted
/// while zero, so split-only request rows still read as schema 1.

// MARK: - ModelUsageRollup

/// Five-minute UTC buckets for 90 days, UTC hours for the remainder of the year.
/// Retaining hours (rather than local days) permits correct day bucketing after travel/DST.
/// Estimated token counts never share a row with measured ones.
nonisolated struct ModelUsageRollup: Hashable, Identifiable, Sendable {
    var source: String
    var model: String
    var start: Date
    var seconds: Int
    var inferred = false
    var tokens = ModelTokenCounts()
    /// API calls, plus one for each record whose call count was not reported.
    var requests: Int = 0
    /// Records whose call count was not reported, such as whole agent runs.
    var runs: Int = 0
    var estimatedUSD: Double = 0
    var pricedTokens: Double = 0
    var pricedRequests: Int = 0
    /// API-equivalent bounds for records whose token split or prompt tier is unknown.
    var rangeLowUSD: Double = 0
    var rangeHighUSD: Double = 0
    var rangedTokens: Double = 0
    var id: String { "\(source)|\(model)|\(start.timeIntervalSince1970)|\(seconds)\(inferred ? "|inferred" : "")" }
}


// MARK: - ModelUsageRollup

/// Short keys keep a year of rows compact. Fields added in schema 2 are omitted
/// while zero, so split-only request rows still read as schema 1.
nonisolated extension ModelUsageRollup: Codable {
    private enum CodingKeys: String, CodingKey {
        case source = "s", model = "m", start = "t", seconds = "d", tokens = "k"
        case requests = "n", estimatedUSD = "c", pricedTokens = "p", pricedRequests = "q"
        case inferred = "i", runs = "r", rangeLowUSD = "lo", rangeHighUSD = "hi", rangedTokens = "rt"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(source: try values.decode(String.self, forKey: .source), model: try values.decode(String.self, forKey: .model),
            start: try values.decode(Date.self, forKey: .start), seconds: try values.decode(Int.self, forKey: .seconds),
            inferred: try values.decodeIfPresent(Bool.self, forKey: .inferred) ?? false,
            tokens: try values.decode(ModelTokenCounts.self, forKey: .tokens), requests: try values.decode(Int.self, forKey: .requests),
            runs: try values.decodeIfPresent(Int.self, forKey: .runs) ?? 0,
            estimatedUSD: try values.decode(Double.self, forKey: .estimatedUSD), pricedTokens: try values.decode(Double.self, forKey: .pricedTokens),
            pricedRequests: try values.decode(Int.self, forKey: .pricedRequests),
            rangeLowUSD: try values.decodeIfPresent(Double.self, forKey: .rangeLowUSD) ?? 0,
            rangeHighUSD: try values.decodeIfPresent(Double.self, forKey: .rangeHighUSD) ?? 0,
            rangedTokens: try values.decodeIfPresent(Double.self, forKey: .rangedTokens) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(source, forKey: .source); try values.encode(model, forKey: .model)
        try values.encode(start, forKey: .start); try values.encode(seconds, forKey: .seconds)
        try values.encode(tokens, forKey: .tokens); try values.encode(requests, forKey: .requests)
        try values.encode(estimatedUSD, forKey: .estimatedUSD); try values.encode(pricedTokens, forKey: .pricedTokens)
        try values.encode(pricedRequests, forKey: .pricedRequests)
        if inferred { try values.encode(inferred, forKey: .inferred) }
        if runs != 0 { try values.encode(runs, forKey: .runs) }
        if rangedTokens != 0 || rangeHighUSD != 0 {
            try values.encode(rangeLowUSD, forKey: .rangeLowUSD); try values.encode(rangeHighUSD, forKey: .rangeHighUSD)
            try values.encode(rangedTokens, forKey: .rangedTokens)
        }
    }
}

