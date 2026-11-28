import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiLimitsParser

/// The `{ window: { duration, timeUnit }, detail: { limit, used, remaining,
/// resetTime } }` entries Kimi Code's `/usages` sends in `limits`, and the
/// kimi.ai billing gateway's `GetUsages` sends per scope. Read without an
/// actor, so the web session's parser can share it.
nonisolated enum KimiLimitsParser {
    /// The used share of the 300-minute entry in a `limits` array.
    static func fiveHour(inLimits value: Any?) -> (percent: Double, resetDate: Date?)? {
        guard let limits = value as? [[String: Any]] else { return nil }
        for limit in limits {
            guard let window = limit["window"] as? [String: Any],
                  minutes(window) == 300,
                  let reading = percent(fromDetail: (limit["detail"] as? [String: Any]) ?? limit) else {
                continue
            }
            return reading
        }
        return nil
    }

    /// `used` (or `limit - remaining`) over `limit`, as a percent in 0...100.
    static func percent(fromDetail detail: [String: Any]) -> (percent: Double, resetDate: Date?)? {
        guard let limit = KimiUsageNormalizer.number(detail["limit"]), limit > 0 else { return nil }
        let used: Double
        if let explicitUsed = KimiUsageNormalizer.number(detail["used"]) {
            used = explicitUsed
        } else if let remaining = KimiUsageNormalizer.number(detail["remaining"]) {
            used = limit - remaining
        } else {
            return nil
        }
        let resetValue = detail["resetTime"] ?? detail["reset_time"] ?? detail["resetAt"] ?? detail["reset_at"]
        return (min(max(used / limit, 0), 1) * 100, date(resetValue as? String))
    }

    /// ISO 8601, with Kimi's nanosecond fractions cut to the six digits
    /// `ISO8601DateFormatter` accepts.
    static func date(_ text: String?) -> Date? {
        guard var value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }

        let fractionalPattern = #"(\.\d{6})\d+(Z|[+-]\d{2}:\d{2})$"#
        if let regex = try? NSRegularExpression(pattern: fractionalPattern),
           let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
           match.numberOfRanges == 3,
           let fractionRange = Range(match.range(at: 1), in: value),
           let suffixRange = Range(match.range(at: 2), in: value) {
            value = String(value[..<fractionRange.lowerBound])
                + String(value[fractionRange])
                + String(value[suffixRange])
        }

        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: value) {
            return date
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    private static func minutes(_ window: [String: Any]) -> Double? {
        guard let duration = KimiUsageNormalizer.number(window["duration"]),
              let unit = (window["timeUnit"] ?? window["time_unit"]) as? String else {
            return nil
        }
        let upper = unit.uppercased()
        if upper.contains("MINUTE") { return duration }
        if upper.contains("HOUR") { return duration * 60 }
        return nil
    }

}

