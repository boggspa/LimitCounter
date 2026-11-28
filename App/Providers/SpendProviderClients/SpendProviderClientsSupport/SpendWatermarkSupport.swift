import Foundation

// MARK: - Spend Provider Watermark Support

/// UTC `yyyy-MM` key for the current billing month.
enum SpendMonthKey {
    static func monthKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM"
        return formatter.string(from: date)
    }
}

/// Result of anchoring a local-spend watermark against the provider's spend.
struct SpendAdjustment {
    let spend: Double
    let localIncrement: Double
}

enum SpendWatermarkMath {
    static func result(
        anchoredSpend: Double,
        accumulatedUSD: Double,
        conversionRate: Double
    ) -> SpendAdjustment {
        let localIncrement = max(accumulatedUSD, 0) * conversionRate
        return SpendAdjustment(
            spend: anchoredSpend + localIncrement,
            localIncrement: localIncrement
        )
    }
}
