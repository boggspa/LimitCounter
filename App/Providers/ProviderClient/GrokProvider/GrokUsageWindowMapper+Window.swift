import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokUsageWindowMapper


// MARK: - GrokUsageWindowMapper (extension)

nonisolated extension GrokUsageWindowMapper {
    static func quotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard snapshot.isObserved else { return nil }
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        if usageKind.contains("weekly") {
            return weeklyQuotaWindow(from: snapshot, now: now)
        }
        if usageKind.contains("credit") {
            return legacyCreditWindow(from: snapshot, now: now)
        }
        if let weeklyWindow = weeklyQuotaWindow(from: snapshot, now: now) {
            return weeklyWindow
        }
        return legacyCreditWindow(from: snapshot, now: now)
    }

    static func weeklyQuotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        let resetText = GrokTextUtilities.firstNonEmpty(
            snapshot.weeklyResetAtText,
            snapshot.nextResetText,
            snapshot.resetAtText
        )
        let hasWeeklySignal = usageKind.contains("weekly")
            || snapshot.weeklyLimitUsedPercent != nil
            || snapshot.weeklyUsedPercent != nil
            || snapshot.limitUsedPercent != nil
            || snapshot.usedPercent != nil
            || snapshot.weeklyLimitUsedDisplay?.isEmpty == false
            || snapshot.weeklyUsedDisplay?.isEmpty == false
            || snapshot.weeklyLimitLeftPercent != nil
            || snapshot.weeklyLeftPercent != nil
            || snapshot.limitLeftPercent != nil
            || snapshot.remainingPercent != nil
            || snapshot.weeklyLimitLeftDisplay?.isEmpty == false
            || snapshot.weeklyLeftDisplay?.isEmpty == false
            || resetText?.localizedCaseInsensitiveContains("weekly") == true
        guard hasWeeklySignal else { return nil }

        let directUsed = firstFinite(
            snapshot.weeklyLimitUsedPercent,
            snapshot.weeklyUsedPercent,
            snapshot.limitUsedPercent,
            snapshot.usedPercent,
            parsePercent(GrokTextUtilities.firstNonEmpty(snapshot.weeklyLimitUsedDisplay, snapshot.weeklyUsedDisplay))
        )
        let left = firstFinite(
            snapshot.weeklyLimitLeftPercent,
            snapshot.weeklyLeftPercent,
            snapshot.limitLeftPercent,
            snapshot.remainingPercent,
            parsePercent(GrokTextUtilities.firstNonEmpty(snapshot.weeklyLimitLeftDisplay, snapshot.weeklyLeftDisplay))
        )

        let usedPercent: Double
        if let directUsed {
            usedPercent = GrokTextUtilities.clampedPercent(directUsed)
        } else if let left {
            usedPercent = GrokTextUtilities.clampedPercent(100 - left)
        } else {
            return nil
        }

        let resetDate = parseResetDate(
            iso: GrokTextUtilities.firstNonEmpty(snapshot.weeklyResetAt, snapshot.nextResetAt, snapshot.resetAt),
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )
        if let resetDate, resetDate < now.addingTimeInterval(-5 * 60) {
            return nil
        }

        return QuotaWindow(
            label: "Weekly",
            windowKind: .weekly,
            used: usedPercent,
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Weekly limit resets \(formatResetText($0))" } ?? "Grok weekly usage limit"
        )
    }

    static func legacyCreditWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard let percent = firstFinite(
            snapshot.creditsUsedPercent,
            parsePercent(snapshot.creditsUsedDisplay)
        ) else {
            return nil
        }

        let resetText = snapshot.resetAtText
        let resetDate = parseResetDate(
            iso: snapshot.resetAt,
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )

        // The old monthly credit snapshot can remain on disk after Grok has
        // switched to weekly quota output. Avoid rendering an expired legacy
        // "Credits" row as if it were current data.
        if let resetDate, resetDate < now {
            return nil
        }
        guard resetDate != nil else { return nil }

        return QuotaWindow(
            label: "Credits",
            windowKind: .sliding,
            used: GrokTextUtilities.clampedPercent(percent),
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Resets \(formatResetText($0))" } ?? "Legacy Grok credit meter"
        )
    }






    private static func firstFinite(_ values: Double?...) -> Double? {
        for value in values {
            guard let value, value.isFinite else { continue }
            return value
        }
        return nil
    }

}
