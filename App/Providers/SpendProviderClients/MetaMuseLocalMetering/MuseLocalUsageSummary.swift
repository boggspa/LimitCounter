import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseLocalUsageSummary

struct MuseLocalUsageSummary {
    struct CostObservation {
        let timestamp: Date
        let costUSD: Double
    }

    let currentMonthCostUSD: Double
    let last30DaysCostUSD: Double
    let inputTokens: Double
    let outputTokens: Double
    let cachedTokens: Double
    let events: [UsageEvent]
    let analyticsBuckets: [UsageAnalyticsBucket]
    let costObservations: [CostObservation]
    /// True when the Muse data home folder exists (even with zero sessions).
    let dataHomeConfigured: Bool

    func costUSD(since date: Date) -> Double {
        costObservations
            .filter { $0.timestamp > date }
            .reduce(0) { $0 + $1.costUSD }
    }
}

