import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageAnalyticsDailySummary

public struct UsageAnalyticsDailySummary: Identifiable, Equatable, Hashable {
    public let id: Date
    public let date: Date
    public let tokens: Double
    public let requests: Double
    public let cost: Double

    public init(date: Date, totals: UsageAnalyticsPeriodTotals) {
        self.id = date
        self.date = date
        self.tokens = totals.tokens
        self.requests = totals.requests
        self.cost = totals.cost
    }
}

