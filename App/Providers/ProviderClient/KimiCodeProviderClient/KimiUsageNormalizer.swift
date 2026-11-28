import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Kimi Code Provider Client

/// A Kimi Code deployment: where its OAuth tokens are renewed, where its
/// coding API lives, and the CLI credential slot that holds its sign-in.
///
/// Kimi Code 2.1 keeps one sign-in per deployment. The mainland-China service
/// (kimi.com) keeps the original `credentials/kimi-code.json`; any other,
/// including the global kimi.ai service, gets `kimi-code-env-<hash>.json`.
// MARK: - KimiUsageNormalizer

enum KimiUsageNormalizer {
    /// `planName`, from `/me`, wins over any plan the payload names.
    static func snapshot(
        from data: Data,
        fetchedAt: Date = Date(),
        planName: String? = nil
    ) throws -> QuotaSnapshot {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Kimi usage response was not a JSON object.")
        }
        return try snapshot(from: payload, fetchedAt: fetchedAt, planName: planName)
    }

    static func snapshot(
        from payload: [String: Any],
        fetchedAt: Date = Date(),
        planName: String? = nil
    ) throws -> QuotaSnapshot {
        // `usages` holds exactly the windows the plan has: Pro and the entry
        // plan get 5h and monthly, Allegretto and Vivace add weekly. The
        // older `limits`/`usage` fields still arrive beside it, but Kimi
        // Code's own `/usage` no longer reads them, so they stand in for a
        // payload without `usages`, and otherwise only correct a `usages`
        // ratio they show to be stale (see `reconcilingStaleRatios`).
        var windows = planWindows(from: payload["usages"])
        if windows.isEmpty {
            windows = legacyWindows(from: payload)
        } else {
            windows = reconcilingStaleRatios(windows, with: payload)
        }

        guard !windows.isEmpty else {
            throw ProviderFetchError.parsingError("Kimi usage response did not contain quota windows.")
        }

        var stats: [QuotaStat] = []
        if let parallel = payload["parallel"] as? [String: Any],
           let parallelLimit = number(parallel["limit"]) {
            stats.append(
                QuotaStat(
                    label: "Parallel Limit",
                    value: parallelLimit,
                    unit: "tasks",
                    subtitle: "Concurrent Kimi Code requests"
                )
            )
        }

        var balances: [QuotaBalance] = []
        if let totalQuota = payload["totalQuota"] as? [String: Any],
           let remaining = number(totalQuota["remaining"]) {
            let limit = number(totalQuota["limit"])
            balances.append(
                QuotaBalance(
                    label: "Total Quota",
                    amount: remaining,
                    unit: "quota",
                    subtitle: limit.map { "\($0.compactString) total membership quota" },
                    resetDate: nil
                )
            )
        }

        return QuotaSnapshot(
            providerID: .kimi,
            displayName: "Kimi Code",
            planName: planName ?? self.planName(from: payload),
            windows: windows,
            stats: stats,
            balances: balances,
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }

    /// The plan name in a `/me` response, such as "Pro".
    static func planName(fromUserInfo data: Data) -> String? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return string(payload["user_level_name"])
    }

    /// The windows in `usages`, in the order Kimi Code lists them. Each entry
    /// is `{ used_ratio, reset_time }`; one the plan lacks is left out.
    private static func planWindows(from value: Any?) -> [QuotaWindow] {
        guard let usages = value as? [String: Any] else { return [] }

        var windows: [QuotaWindow] = []
        if let entry = usageEntry(usages["limit_5h"]) {
            windows.append(percentWindow(
                label: "5H",
                kind: .sliding,
                entry: entry,
                subtitle: "Rolling 5h quota"
            ))
        }
        if let entry = usageEntry(usages["limit_7d"]) {
            windows.append(percentWindow(
                label: "Weekly",
                kind: .weekly,
                entry: entry,
                subtitle: "Kimi Code membership quota"
            ))
        }
        if let entry = usageEntry(usages["limit_month_total"]) {
            windows.append(percentWindow(
                label: "Monthly",
                kind: .monthly,
                entry: entry,
                subtitle: monthlySubtitle(
                    totalRatio: entry.usedRatio,
                    codeRatio: usageEntry(usages["limit_month_code"])?.usedRatio
                )
            ))
        }
        return windows
    }

    private static func usageEntry(_ value: Any?) -> (usedRatio: Double, resetDate: Date?)? {
        guard let entry = value as? [String: Any],
              let usedRatio = number(entry["used_ratio"]),
              usedRatio.isFinite else {
            return nil
        }
        return (usedRatio, date(entry["reset_time"]))
    }

    private static func percentWindow(
        label: String,
        kind: QuotaWindowKind,
        entry: (usedRatio: Double, resetDate: Date?),
        subtitle: String
    ) -> QuotaWindow {
        QuotaWindow(
            label: label,
            windowKind: kind,
            used: clampedRatio(entry.usedRatio) * 100,
            total: 100,
            resetDate: entry.resetDate,
            unit: "%",
            subtitle: subtitle
        )
    }

    /// The monthly quota is shared with the Kimi app, so the window says how
    /// it splits, rounded as Kimi Code's `/usage` rounds it.
    private static func monthlySubtitle(totalRatio: Double, codeRatio: Double?) -> String {
        guard let codeRatio else { return "Shared Kimi membership quota" }
        let code = clampedRatio(codeRatio)
        let app = clampedRatio(((totalRatio - code) * 1_000_000).rounded() / 1_000_000)
        return "Kimi Code \(Int((code * 100).rounded()))% · Kimi app \(Int((app * 100).rounded()))%"
    }

    private static func clampedRatio(_ ratio: Double) -> Double {
        min(max(ratio, 0), 1)
    }

    /// `usages` can report a stale `used_ratio` of 0 for a window the account
    /// has already exhausted, while the `limits` entry beside it (same window,
    /// same reset time) says `used == limit` and Kimi answers 403. Where a
    /// plan window has a legacy twin, the more-exhausted of the two is shown:
    /// the 300-minute `limits` entry for 5H, and `usage` for Weekly. A plan
    /// without a weekly window does not gain one from `usage`.
    private static func reconcilingStaleRatios(
        _ windows: [QuotaWindow],
        with payload: [String: Any]
    ) -> [QuotaWindow] {
        let legacyFiveHour = KimiLimitsParser.fiveHour(inLimits: payload["limits"])
        let legacyWeekly = (payload["usage"] as? [String: Any]).flatMap(KimiLimitsParser.percent(fromDetail:))
        return windows.map { window in
            let legacy: (percent: Double, resetDate: Date?)?
            switch window.windowKind {
            case .sliding: legacy = legacyFiveHour
            case .weekly: legacy = legacyWeekly
            default: legacy = nil
            }
            guard let legacy, legacy.percent > window.used else { return window }
            return QuotaWindow(
                label: window.label,
                windowKind: window.windowKind,
                used: legacy.percent,
                total: window.total,
                resetDate: window.resetDate ?? legacy.resetDate,
                unit: window.unit,
                subtitle: window.subtitle
            )
        }
    }

    /// Windows from the payload Kimi Code sent before `usages`: rolling
    /// `limits` in quota units, and `usage` as the weekly quota.
    private static func legacyWindows(from payload: [String: Any]) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []

        if let limits = payload["limits"] as? [[String: Any]] {
            for limit in limits {
                let detail = (limit["detail"] as? [String: Any]) ?? limit
                let window = limit["window"] as? [String: Any]
                let label = labelForLimitWindow(window)
                let subtitle = subtitleForLimitWindow(window)
                if let quotaWindow = quotaWindow(
                    label: label,
                    kind: .sliding,
                    detail: detail,
                    subtitle: subtitle
                ) {
                    windows.append(quotaWindow)
                }
            }
        }

        if let usage = payload["usage"] as? [String: Any],
           let weeklyWindow = quotaWindow(
                label: "Weekly",
                kind: .weekly,
                detail: usage,
                subtitle: "Kimi Code membership quota"
           ) {
            windows.append(weeklyWindow)
        }

        return windows
    }

    private static func quotaWindow(
        label: String,
        kind: QuotaWindowKind,
        detail: [String: Any],
        subtitle: String?
    ) -> QuotaWindow? {
        let limit = number(detail["limit"])
        let remaining = number(detail["remaining"])
        let explicitUsed = number(detail["used"])
        let resetDate = date(detail["resetTime"] ?? detail["reset_time"] ?? detail["resetAt"] ?? detail["reset_at"])

        guard limit != nil || remaining != nil || explicitUsed != nil else {
            return nil
        }

        let used: Double
        if let explicitUsed {
            if let limit {
                used = min(max(explicitUsed, 0), limit)
            } else {
                used = max(explicitUsed, 0)
            }
        } else if let limit, let remaining {
            used = min(max(limit - remaining, 0), limit)
        } else {
            used = 0
        }

        return QuotaWindow(
            label: label,
            windowKind: kind,
            used: used,
            total: limit,
            resetDate: resetDate,
            unit: "quota",
            subtitle: subtitle
        )
    }

    private static func labelForLimitWindow(_ window: [String: Any]?) -> String {
        guard let duration = number(window?["duration"]),
              let unit = string(window?["timeUnit"] ?? window?["time_unit"]) else {
            return "Rolling"
        }

        return durationLabel(duration: duration, timeUnit: unit) ?? "Rolling"
    }

    private static func subtitleForLimitWindow(_ window: [String: Any]?) -> String {
        guard let duration = number(window?["duration"]),
              let unit = string(window?["timeUnit"] ?? window?["time_unit"]),
              let label = durationLabel(duration: duration, timeUnit: unit)?.lowercased() else {
            return "Rolling quota window"
        }

        return "Rolling \(label) quota"
    }

    private static func durationLabel(duration: Double, timeUnit: String) -> String? {
        let unit = timeUnit.uppercased()
        let rounded = Int(duration.rounded())

        if unit.contains("MINUTE") {
            if rounded % 60 == 0 {
                return "\(rounded / 60)H"
            }
            return "\(rounded)M"
        }

        if unit.contains("HOUR") {
            return "\(rounded)H"
        }

        if unit.contains("DAY") {
            return "\(rounded)D"
        }

        return nil
    }

    private static func planName(from payload: [String: Any]) -> String? {
        let user = payload["user"] as? [String: Any]
        let membership = user?["membership"] as? [String: Any]
        if let level = string(membership?["level"]) {
            return membershipName(for: level)
        }
        if let subType = string(payload["subType"]) {
            return prettyRawName(subType, droppingPrefix: "TYPE_")
        }
        return nil
    }

    private static func membershipName(for rawLevel: String) -> String {
        switch rawLevel.uppercased() {
        case "LEVEL_FREE":
            return "Adagio"
        case "LEVEL_BEGINNER", "BEGINNER",
             "LEVEL_BASIC", "BASIC",
             "LEVEL_MODERATO", "MODERATO":
            return "Moderato"
        case "LEVEL_INTERMEDIATE", "INTERMEDIATE",
             "LEVEL_PRO", "PRO",
             "LEVEL_ALLEGRETTO", "ALLEGRETTO":
            return "Allegretto"
        case "LEVEL_ADVANCED", "ADVANCED",
             "LEVEL_MAX", "MAX",
             "LEVEL_ALLEGRO", "ALLEGRO":
            return "Allegro"
        case "LEVEL_ULTRA", "ULTRA",
             "LEVEL_VIVACE", "VIVACE",
             "LEVEL_STANDARD", "STANDARD":
            return "Vivace"
        default:
            return prettyRawName(rawLevel, droppingPrefix: "LEVEL_")
        }
    }

    private static func prettyRawName(_ raw: String, droppingPrefix prefix: String) -> String {
        let trimmed = raw.uppercased().hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
        return trimmed
            .split(separator: "_")
            .map { part in
                let lower = part.lowercased()
                return lower.prefix(1).uppercased() + lower.dropFirst()
            }
            .joined(separator: " ")
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let value = value as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return String(describing: value)
    }

    private static func date(_ value: Any?) -> Date? {
        KimiLimitsParser.date(string(value))
    }
}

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
        guard let limit = number(detail["limit"]), limit > 0 else { return nil }
        let used: Double
        if let explicitUsed = number(detail["used"]) {
            used = explicitUsed
        } else if let remaining = number(detail["remaining"]) {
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
        guard let duration = number(window["duration"]),
              let unit = (window["timeUnit"] ?? window["time_unit"]) as? String else {
            return nil
        }
        let upper = unit.uppercased()
        if upper.contains("MINUTE") { return duration }
        if upper.contains("HOUR") { return duration * 60 }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}

// Legacy CodexImportService kept for backward compatibility
public enum CodexImportService {
    public typealias ImportError = CredentialImportService.ImportError
}
