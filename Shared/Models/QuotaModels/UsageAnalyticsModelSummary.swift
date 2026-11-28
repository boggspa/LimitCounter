import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageAnalyticsModelSummary

public struct UsageAnalyticsModelSummary: Identifiable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let tokens: Double
    public let requests: Double
    public let cost: Double
    public let fractionOfMax: Double
    public let fractionOfTotal: Double

    public init(
        name: String,
        tokens: Double,
        requests: Double = 0,
        cost: Double = 0,
        fractionOfMax: Double,
        fractionOfTotal: Double
    ) {
        self.id = name
        self.name = name
        self.tokens = tokens
        self.requests = requests
        self.cost = cost
        self.fractionOfMax = min(max(fractionOfMax, 0), 1)
        self.fractionOfTotal = min(max(fractionOfTotal, 0), 1)
    }
}

