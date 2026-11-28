import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiWebMembershipParser

nonisolated enum KimiWebMembershipParser {
    /// The `FEATURE_CODING` entry of a `GetUsages` reply, shaped
    /// `{ usages: [{ scope, detail, limits: [{ window, detail }] }] }`; its
    /// 300-minute `limits` entry is the 5-hour window.
    static func fiveHourUsage(from data: Data) -> KimiWebFiveHourUsageReading? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usages = payload["usages"] as? [[String: Any]] else {
            return nil
        }
        let coding = usages.first { string($0["scope"]) == "FEATURE_CODING" }
            ?? (usages.count == 1 ? usages.first : nil)
        guard let coding,
              let reading = KimiLimitsParser.fiveHour(inLimits: coding["limits"]) else {
            return nil
        }
        return KimiWebFiveHourUsageReading(usedPercent: reading.percent, resetDate: reading.resetDate)
    }

    static func monthlyUsage(from data: Data) -> KimiWebMonthlyUsageReading? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let balance = dictionary(payload["subscription_balance"])
                ?? dictionary(payload["subscriptionBalance"]) else {
            return nil
        }

        // Kimi's own web client treats an omitted proto default as zero at the
        // start of a fresh subscription cycle.
        let rawRatio = number(balance["amount_used_ratio"] ?? balance["amountUsedRatio"]) ?? 0
        let usedPercent = rawRatio <= 1 ? rawRatio * 100 : rawRatio
        let resetDate = date(balance["expire_time"] ?? balance["expireTime"])
        return KimiWebMonthlyUsageReading(
            usedPercent: min(max(usedPercent, 0), 100),
            resetDate: resetDate
        )
    }

    static func refreshedTokens(from data: Data, previousRefreshToken: String?) -> KimiWebSessionTokens? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = string(payload["access_token"] ?? payload["accessToken"]) else {
            return nil
        }
        return KimiWebSessionTokens(
            accessToken: accessToken,
            refreshToken: string(payload["refresh_token"] ?? payload["refreshToken"])
                ?? previousRefreshToken
        )
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func date(_ value: Any?) -> Date? {
        if let value = value as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: value) { return date }
            if let date = ISO8601DateFormatter().date(from: value) { return date }
            if let seconds = Double(value) { return epochDate(seconds) }
        }
        if let value = number(value) {
            return epochDate(value)
        }
        if let timestamp = value as? [String: Any],
           let seconds = number(timestamp["seconds"]) {
            return epochDate(seconds)
        }
        return nil
    }

    private static func epochDate(_ value: Double) -> Date {
        Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1_000 : value)
    }
}

