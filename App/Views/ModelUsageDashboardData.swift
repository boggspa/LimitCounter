import Foundation






enum ModelUsageFormat {
    /// One figure only when every priced token was priced exactly; otherwise a range.
    static func estimate(_ totals: ModelUsageInsightTotals) -> String {
        guard let bounds = totals.estimateBounds else { return "—" }
        guard bounds.lowerBound != bounds.upperBound else { return money(bounds.lowerBound) }
        return "\(money(bounds.lowerBound))–\(money(bounds.upperBound))"
    }

    /// Whole runs are never called calls: their API call counts were not recorded.
    static func requests(_ requests: Double, runs: Double) -> String {
        let count = tokens(requests)
        if runs <= 0 { return "\(count) calls" }
        return runs >= requests ? "\(count) runs" : "\(count) calls & runs"
    }

    static func tokens(_ value: Double) -> String {
        if value >= 1_000_000_000 { return String(format: "%.2fB", value / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.2fM", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", value / 1_000) }
        return value.formatted(.number.precision(.fractionLength(0)))
    }
    static func money(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }
    static func rate(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.currency(code: "USD").precision(.fractionLength(0...6)))
    }
}
