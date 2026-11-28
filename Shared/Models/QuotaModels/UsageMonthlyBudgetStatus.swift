import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageBudgetState

public enum UsageBudgetState: String, Codable, Hashable {
    case underBudget
    case halfUsed
    case approaching
    case overBudget
}


// MARK: - UsageMonthlyBudgetStatus

public struct UsageMonthlyBudgetStatus: Equatable, Hashable {
    public let budgetUSD: Double
    public let monthToDateUSD: Double
    public let projectedUSD: Double
    public let fractionUsed: Double
    public let projectedFraction: Double
    public let state: UsageBudgetState

    public var severity: QuotaSignalSeverity {
        switch state {
        case .underBudget, .halfUsed:
            return .info
        case .approaching:
            return .warning
        case .overBudget:
            return .critical
        }
    }

    public var statusTitle: String {
        switch state {
        case .underBudget:
            return "Budget on track"
        case .halfUsed:
            return "50% budget mark"
        case .approaching:
            return "Approaching budget"
        case .overBudget:
            return "Over monthly budget"
        }
    }

    public var projectedPercentageText: String {
        "\(Int((projectedFraction * 100).rounded()))%"
    }

    public var usedPercentageText: String {
        "\(Int((fractionUsed * 100).rounded()))%"
    }

    public var insightMessage: String {
        switch state {
        case .underBudget:
            return "Projected \(formattedMetricValue(projectedUSD, unit: "$")) is \(projectedPercentageText) of the \(formattedMetricValue(budgetUSD, unit: "$")) monthly budget."
        case .halfUsed:
            return "Projected \(formattedMetricValue(projectedUSD, unit: "$")) reaches \(projectedPercentageText) of the \(formattedMetricValue(budgetUSD, unit: "$")) monthly budget."
        case .approaching:
            return "Projected \(formattedMetricValue(projectedUSD, unit: "$")) is near the \(formattedMetricValue(budgetUSD, unit: "$")) monthly budget."
        case .overBudget:
            return "Projected \(formattedMetricValue(projectedUSD, unit: "$")) exceeds the \(formattedMetricValue(budgetUSD, unit: "$")) monthly budget."
        }
    }

    public init?(
        budgetUSD: Double?,
        monthToDate: UsageAnalyticsPeriodTotals,
        projectedMonth: UsageAnalyticsPeriodTotals
    ) {
        guard
            let budgetUSD,
            budgetUSD.isFinite,
            budgetUSD > 0,
            monthToDate.cost > 0 || projectedMonth.cost > 0
        else {
            return nil
        }

        self.budgetUSD = budgetUSD
        self.monthToDateUSD = monthToDate.cost
        self.projectedUSD = projectedMonth.cost
        self.fractionUsed = monthToDate.cost / budgetUSD
        self.projectedFraction = projectedMonth.cost / budgetUSD

        let strongestFraction = max(fractionUsed, projectedFraction)
        if strongestFraction >= 1 {
            self.state = .overBudget
        } else if strongestFraction >= 0.8 {
            self.state = .approaching
        } else if strongestFraction >= 0.5 {
            self.state = .halfUsed
        } else {
            self.state = .underBudget
        }
    }
}

