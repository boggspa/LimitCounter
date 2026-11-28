import Foundation















// MARK: - ModelUsageTotals

nonisolated struct ModelUsageTotals {
    var tokens = ModelTokenCounts()
    var requests = 0
    var runs = 0
    var estimatedUSD: Double = 0
    var pricedTokens: Double = 0
    var pricedRequests = 0
    var rangeLowUSD: Double = 0
    var rangeHighUSD: Double = 0
    var rangedTokens: Double = 0
    var cacheShare: Double { tokens.prompt > 0 ? tokens.cacheRead / tokens.prompt : 0 }
    var priceCoverage: Double { tokens.total > 0 ? pricedTokens / tokens.total : 0 }
    var hasEstimate: Bool { pricedRequests > 0 }

    init(_ rows: [ModelUsageRollup] = []) {
        for row in rows {
            tokens.add(row.tokens); requests += row.requests; runs += row.runs; estimatedUSD += row.estimatedUSD
            pricedTokens += row.pricedTokens; pricedRequests += row.pricedRequests
            rangeLowUSD += row.rangeLowUSD; rangeHighUSD += row.rangeHighUSD; rangedTokens += row.rangedTokens
        }
    }
}

