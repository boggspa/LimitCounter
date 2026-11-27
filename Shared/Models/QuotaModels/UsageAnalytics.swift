import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Usage Analytics

public enum UsageAnalyticsSource: String, Codable, Hashable {
    case officialAPI
    case localEstimate
    case localTelemetry
    case manualAnchor
}

public struct UsageAnalyticsBucket: Codable, Identifiable, Equatable, Hashable {
    public let id: String
    public let startDate: Date
    public let endDate: Date
    public let model: String?
    public let projectID: String?
    public let inputTokens: Double
    public let outputTokens: Double
    public let cachedInputTokens: Double
    public let requests: Double
    public let costUSD: Double?
    public let source: UsageAnalyticsSource
    public let note: String?

    public var totalTokens: Double {
        inputTokens + outputTokens + cachedInputTokens
    }

    public var hasUsage: Bool {
        totalTokens > 0 || requests > 0 || (costUSD ?? 0) > 0
    }

    public init(
        id: String? = nil,
        startDate: Date,
        endDate: Date,
        model: String? = nil,
        projectID: String? = nil,
        inputTokens: Double = 0,
        outputTokens: Double = 0,
        cachedInputTokens: Double = 0,
        requests: Double = 0,
        costUSD: Double? = nil,
        source: UsageAnalyticsSource,
        note: String? = nil
    ) {
        self.startDate = startDate
        self.endDate = endDate
        self.model = model
        self.projectID = projectID
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.requests = requests
        self.costUSD = costUSD
        self.source = source
        self.note = note
        self.id = id ?? Self.stableID(
            startDate: startDate,
            endDate: endDate,
            model: model,
            projectID: projectID,
            source: source,
            note: note
        )
    }

    private static func stableID(
        startDate: Date,
        endDate: Date,
        model: String?,
        projectID: String?,
        source: UsageAnalyticsSource,
        note: String?
    ) -> String {
        [
            source.rawValue,
            String(Int(startDate.timeIntervalSince1970)),
            String(Int(endDate.timeIntervalSince1970)),
            model ?? "all-models",
            projectID ?? "all-projects",
            note ?? ""
        ].joined(separator: "|")
    }
}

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

public enum UsageAnalyticsInsightKind: String, Codable, Hashable {
    case budgetStatus
    case projectedMonth
    case usageSpike
    case topModel
}

public struct UsageAnalyticsInsight: Identifiable, Equatable, Hashable {
    public let id: String
    public let kind: UsageAnalyticsInsightKind
    public let title: String
    public let message: String
    public let severity: QuotaSignalSeverity

    public init(
        id: String? = nil,
        kind: UsageAnalyticsInsightKind,
        title: String,
        message: String,
        severity: QuotaSignalSeverity
    ) {
        self.kind = kind
        self.title = title
        self.message = message
        self.severity = severity
        self.id = id ?? [kind.rawValue, title, message].joined(separator: "|")
    }
}

public enum UsageBudgetState: String, Codable, Hashable {
    case underBudget
    case halfUsed
    case approaching
    case overBudget
}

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

public struct UsageAnalyticsIntelligence: Equatable, Hashable {
    public let daily: [UsageAnalyticsDailySummary]
    public let today: UsageAnalyticsPeriodTotals
    public let sevenDay: UsageAnalyticsPeriodTotals
    public let thirtyDay: UsageAnalyticsPeriodTotals
    public let monthToDate: UsageAnalyticsPeriodTotals
    public let projectedMonth: UsageAnalyticsPeriodTotals
    public let monthlyBudget: UsageMonthlyBudgetStatus?
    public let previousSevenDayAverage: UsageAnalyticsPeriodTotals
    public let topModels: [UsageAnalyticsModelSummary]
    public let insights: [UsageAnalyticsInsight]
    public let elapsedMonthDays: Int
    public let totalMonthDays: Int
    public let axisDates: [Date]

    public var hasCost: Bool {
        daily.contains { $0.cost > 0 } || today.cost > 0 || thirtyDay.cost > 0 || projectedMonth.cost > 0
    }

    public init(
        buckets: [UsageAnalyticsBucket],
        monthlyBudgetUSD: Double? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        let usableBuckets = buckets.filter { $0.hasUsage && $0.startDate <= now }
        let dayStart = calendar.startOfDay(for: now)
        let sevenDayStart = calendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let thirtyDayStart = calendar.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let previousSevenDayStart = calendar.date(byAdding: .day, value: -7, to: dayStart) ?? dayStart
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? dayStart
        let totalMonthDays = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
        let elapsedMonthDays = min(
            max((calendar.dateComponents([.day], from: monthStart, to: dayStart).day ?? 0) + 1, 1),
            totalMonthDays
        )

        var dailyTotals: [Date: UsageAnalyticsPeriodTotals] = [:]
        var modelTotals: [String: UsageAnalyticsPeriodTotals] = [:]

        for bucket in usableBuckets where bucket.startDate >= thirtyDayStart {
            let day = calendar.startOfDay(for: bucket.startDate)
            var totals = dailyTotals[day] ?? UsageAnalyticsPeriodTotals()
            totals.add(bucket)
            dailyTotals[day] = totals

            if let model = bucket.model, bucket.totalTokens > 0 || bucket.requests > 0 || (bucket.costUSD ?? 0) > 0 {
                var modelTotal = modelTotals[model] ?? UsageAnalyticsPeriodTotals()
                modelTotal.add(bucket)
                modelTotals[model] = modelTotal
            }
        }

        let daily = dailyTotals
            .map { UsageAnalyticsDailySummary(date: $0.key, totals: $0.value) }
            .sorted { $0.date < $1.date }

        let today = Self.periodTotals(from: usableBuckets, since: dayStart)
        let sevenDay = Self.periodTotals(from: usableBuckets, since: sevenDayStart)
        let thirtyDay = Self.periodTotals(from: usableBuckets, since: thirtyDayStart)
        let monthToDate = Self.periodTotals(from: usableBuckets, since: monthStart)
        let projectedMonth = monthToDate.scaled(by: Double(totalMonthDays) / Double(elapsedMonthDays))
        let monthlyBudget = UsageMonthlyBudgetStatus(
            budgetUSD: monthlyBudgetUSD,
            monthToDate: monthToDate,
            projectedMonth: projectedMonth
        )

        let previousSevenBuckets = usableBuckets.filter {
            $0.startDate >= previousSevenDayStart && $0.startDate < dayStart
        }
        let previousSevenTotals = Self.periodTotals(from: previousSevenBuckets, since: previousSevenDayStart)
        let comparisonDays = Set(previousSevenBuckets.map { calendar.startOfDay(for: $0.startDate) })
        let comparisonDayCount = max(1, min(7, comparisonDays.count))
        let previousSevenDayAverage = previousSevenTotals.scaled(by: 1 / Double(comparisonDayCount))

        let maxTokens = max(modelTotals.values.map(\.tokens).max() ?? 0, 1)
        let totalModelTokens = max(modelTotals.values.reduce(0) { $0 + $1.tokens }, 1)
        let topModels = modelTotals
            .map {
                UsageAnalyticsModelSummary(
                    name: $0.key,
                    tokens: $0.value.tokens,
                    requests: $0.value.requests,
                    cost: $0.value.cost,
                    fractionOfMax: $0.value.tokens / maxTokens,
                    fractionOfTotal: $0.value.tokens / totalModelTokens
                )
            }
            .sorted {
                if $0.tokens == $1.tokens { return $0.name < $1.name }
                return $0.tokens > $1.tokens
            }

        self.daily = daily
        self.today = today
        self.sevenDay = sevenDay
        self.thirtyDay = thirtyDay
        self.monthToDate = monthToDate
        self.projectedMonth = projectedMonth
        self.monthlyBudget = monthlyBudget
        self.previousSevenDayAverage = previousSevenDayAverage
        self.topModels = topModels
        self.elapsedMonthDays = elapsedMonthDays
        self.totalMonthDays = totalMonthDays
        self.axisDates = Self.axisDates(for: daily, calendar: calendar)
        self.insights = Self.makeInsights(
            today: today,
            thirtyDay: thirtyDay,
            projectedMonth: projectedMonth,
            monthlyBudget: monthlyBudget,
            previousSevenDayAverage: previousSevenDayAverage,
            topModels: topModels,
            elapsedMonthDays: elapsedMonthDays
        )
    }

    private static func axisDates(for daily: [UsageAnalyticsDailySummary], calendar: Calendar) -> [Date] {
        guard let first = daily.first?.date, let last = daily.last?.date else { return [] }
        if calendar.isDate(first, inSameDayAs: last) {
            return [first]
        }
        return [first, last]
    }

    private static func periodTotals(
        from buckets: [UsageAnalyticsBucket],
        since startDate: Date
    ) -> UsageAnalyticsPeriodTotals {
        var totals = UsageAnalyticsPeriodTotals()
        for bucket in buckets where bucket.startDate >= startDate {
            totals.add(bucket)
        }
        return totals
    }

    private static func makeInsights(
        today: UsageAnalyticsPeriodTotals,
        thirtyDay: UsageAnalyticsPeriodTotals,
        projectedMonth: UsageAnalyticsPeriodTotals,
        monthlyBudget: UsageMonthlyBudgetStatus?,
        previousSevenDayAverage: UsageAnalyticsPeriodTotals,
        topModels: [UsageAnalyticsModelSummary],
        elapsedMonthDays: Int
    ) -> [UsageAnalyticsInsight] {
        var insights: [UsageAnalyticsInsight] = []

        if let monthlyBudget {
            insights.append(
                UsageAnalyticsInsight(
                    kind: .budgetStatus,
                    title: monthlyBudget.statusTitle,
                    message: monthlyBudget.insightMessage,
                    severity: monthlyBudget.severity
                )
            )
        }

        if projectedMonth.cost > 0 {
            let warningFloor = max(thirtyDay.cost * 1.35, thirtyDay.cost + 25)
            insights.append(
                UsageAnalyticsInsight(
                    kind: .projectedMonth,
                    title: "Projected month",
                    message: "At the current pace, this month lands near \(formattedMetricValue(projectedMonth.cost, unit: "$")) based on \(elapsedMonthDays) \(elapsedMonthDays == 1 ? "day" : "days") of usage.",
                    severity: projectedMonth.cost >= warningFloor ? .warning : .info
                )
            )
        } else if projectedMonth.tokens > 0 {
            insights.append(
                UsageAnalyticsInsight(
                    kind: .projectedMonth,
                    title: "Projected month",
                    message: "At the current pace, this month lands near \(projectedMonth.tokens.compactString) tokens.",
                    severity: .info
                )
            )
        }

        if today.cost > 0, previousSevenDayAverage.cost > 0 {
            let ratio = today.cost / previousSevenDayAverage.cost
            if ratio >= 1.5 && today.cost - previousSevenDayAverage.cost >= 1 {
                insights.append(
                    UsageAnalyticsInsight(
                        kind: .usageSpike,
                        title: "Today is above usual",
                        message: "Cost is \(Self.ratioText(ratio)) the recent daily average.",
                        severity: ratio >= 2.5 ? .critical : .warning
                    )
                )
            }
        } else if today.tokens > 0, previousSevenDayAverage.tokens > 0 {
            let ratio = today.tokens / previousSevenDayAverage.tokens
            if ratio >= 1.5 && today.tokens - previousSevenDayAverage.tokens >= 25_000 {
                insights.append(
                    UsageAnalyticsInsight(
                        kind: .usageSpike,
                        title: "Today is above usual",
                        message: "Tokens are \(Self.ratioText(ratio)) the recent daily average.",
                        severity: ratio >= 2.5 ? .critical : .warning
                    )
                )
            }
        }

        if let topModel = topModels.first, topModel.fractionOfTotal >= 0.5 {
            let percentage = Int((topModel.fractionOfTotal * 100).rounded())
            insights.append(
                UsageAnalyticsInsight(
                    kind: .topModel,
                    title: "Top model driver",
                    message: "\(topModel.name) accounts for \(percentage)% of 30-day token volume.",
                    severity: .info
                )
            )
        }

        return insights
    }

    private static func ratioText(_ ratio: Double) -> String {
        String(format: "%.1fx", ratio)
    }
}

