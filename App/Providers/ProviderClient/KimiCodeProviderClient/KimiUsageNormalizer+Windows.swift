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

extension KimiUsageNormalizer {

    /// The windows in `usages`, in the order Kimi Code lists them. Each entry
    /// is `{ used_ratio, reset_time }`; one the plan lacks is left out.
    static func planWindows(from value: Any?) -> [QuotaWindow] {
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
    static func usageEntry(_ value: Any?) -> (usedRatio: Double, resetDate: Date?)? {
        guard let entry = value as? [String: Any],
              let usedRatio = number(entry["used_ratio"]),
              usedRatio.isFinite else {
            return nil
        }
        return (usedRatio, date(entry["reset_time"]))
    }
    static func percentWindow(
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
    static func monthlySubtitle(totalRatio: Double, codeRatio: Double?) -> String {
        guard let codeRatio else { return "Shared Kimi membership quota" }
        let code = clampedRatio(codeRatio)
        let app = clampedRatio(((totalRatio - code) * 1_000_000).rounded() / 1_000_000)
        return "Kimi Code \(Int((code * 100).rounded()))% · Kimi app \(Int((app * 100).rounded()))%"
    }
    static func clampedRatio(_ ratio: Double) -> Double {
        min(max(ratio, 0), 1)
    }
    /// `usages` can report a stale `used_ratio` of 0 for a window the account
    /// has already exhausted, while the `limits` entry beside it (same window,
    /// same reset time) says `used == limit` and Kimi answers 403. Where a
    /// plan window has a legacy twin, the more-exhausted of the two is shown:
    /// the 300-minute `limits` entry for 5H, and `usage` for Weekly. A plan
    /// without a weekly window does not gain one from `usage`.
    static func reconcilingStaleRatios(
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
    static func legacyWindows(from payload: [String: Any]) -> [QuotaWindow] {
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
    static func quotaWindow(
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
    static func labelForLimitWindow(_ window: [String: Any]?) -> String {
        guard let duration = number(window?["duration"]),
              let unit = string(window?["timeUnit"] ?? window?["time_unit"]) else {
            return "Rolling"
        }

        return durationLabel(duration: duration, timeUnit: unit) ?? "Rolling"
    }
    static func subtitleForLimitWindow(_ window: [String: Any]?) -> String {
        guard let duration = number(window?["duration"]),
              let unit = string(window?["timeUnit"] ?? window?["time_unit"]),
              let label = durationLabel(duration: duration, timeUnit: unit)?.lowercased() else {
            return "Rolling quota window"
        }

        return "Rolling \(label) quota"
    }
    static func durationLabel(duration: Double, timeUnit: String) -> String? {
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
}
