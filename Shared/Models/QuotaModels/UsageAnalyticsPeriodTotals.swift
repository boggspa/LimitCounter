import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageAnalyticsPeriodTotals

public struct UsageAnalyticsPeriodTotals: Equatable, Hashable {
    public var tokens: Double
    public var requests: Double
    public var cost: Double

    public var hasUsage: Bool {
        tokens > 0 || requests > 0 || cost > 0
    }

    public init(tokens: Double = 0, requests: Double = 0, cost: Double = 0) {
        self.tokens = tokens
        self.requests = requests
        self.cost = cost
    }

    public mutating func add(_ bucket: UsageAnalyticsBucket) {
        tokens += bucket.totalTokens
        requests += bucket.requests
        cost += bucket.costUSD ?? 0
    }

    public func scaled(by factor: Double) -> UsageAnalyticsPeriodTotals {
        UsageAnalyticsPeriodTotals(
            tokens: tokens * factor,
            requests: requests * factor,
            cost: cost * factor
        )
    }
}

