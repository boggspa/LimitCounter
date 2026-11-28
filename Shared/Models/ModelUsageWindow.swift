import Foundation








/// Five-minute UTC buckets for 90 days, UTC hours for the remainder of the year.
/// Retaining hours (rather than local days) permits correct day bucketing after travel/DST.
/// Estimated token counts never share a row with measured ones.

// MARK: - ModelUsageWindow

nonisolated enum ModelUsageWindow: String, CaseIterable, Identifiable {
    case hour = "1H", day = "24H", week = "7D", month = "30D", quarter = "90D"
    var id: String { rawValue }
    var seconds: TimeInterval {
        switch self {
        case .hour: return 3600
        case .day: return 86400
        case .week: return 7 * 86400
        case .month: return 30 * 86400
        case .quarter: return 90 * 86400
        }
    }
}

