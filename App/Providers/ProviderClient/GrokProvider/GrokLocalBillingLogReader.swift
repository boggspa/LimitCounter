import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokLocalBillingLogReader

nonisolated enum GrokLocalBillingLogReader {
    private static let maxTailBytes: UInt64 = 1_000_000

    static func latestSnapshot(rootURL: URL, now: Date = Date()) -> GrokUsageSnapshot? {
        let logURL = rootURL.appendingPathComponent("logs/unified.jsonl")
        guard let text = readTailText(from: logURL) else {
            return nil
        }

        let decoder = JSONDecoder()
        let entries = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line -> BillingLogEntry? in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? decoder.decode(BillingLogEntry.self, from: data)
            }

        for index in entries.indices.reversed() {
            let entry = entries[index]
            guard entry.messageContainsBillingConfig else {
                continue
            }
            let priorUsage = mostRecentUsagePercent(
                before: index,
                in: entries,
                matchingPeriodOf: entry
            )
            if let snapshot = snapshot(from: entry, priorUsageInSamePeriod: priorUsage, now: now) {
                return snapshot
            }
        }

        return nil
    }

    private static func readTailText(from url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        let fileSize = size.uint64Value
        let offset = fileSize > maxTailBytes ? fileSize - maxTailBytes : 0
        do {
            try handle.seek(toOffset: offset)
            let data = handle.readDataToEndOfFile()
            guard !data.isEmpty else { return nil }
            var text = String(decoding: data, as: UTF8.self)
            if offset > 0, let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            return text
        } catch {
            return nil
        }
    }

    private static func snapshot(
        from entry: BillingLogEntry,
        priorUsageInSamePeriod: Double?,
        now: Date
    ) -> GrokUsageSnapshot? {
        guard let config = entry.ctx?.config else {
            return nil
        }

        let periodType = config.currentPeriod?.type?.uppercased() ?? ""
        let periodStart = GrokTextUtilities.firstNonEmpty(config.currentPeriod?.start, config.billingPeriodStart)
        let periodEnd = GrokTextUtilities.firstNonEmpty(config.currentPeriod?.end, config.billingPeriodEnd)
        let periodStartDate = periodStart.flatMap(GrokTextUtilities.parseISODate)
        let periodEndDate = periodEnd.flatMap(GrokTextUtilities.parseISODate)
        let isWeekly = periodType.contains("WEEKLY")
            || periodDurationSeconds(start: periodStartDate, end: periodEndDate).map { $0 <= 8 * 24 * 60 * 60 } == true
        let used: Double
        if let reportedUsage = config.creditUsagePercent {
            used = reportedUsage
        } else if let priorUsageInSamePeriod {
            // A missing value later in the same period is a transient omission,
            // not evidence that usage reset again.
            used = priorUsageInSamePeriod
        } else {
            // A dated billing period alone says nothing about consumption.
            // Let the CLI or the last observed reading supply the percentage.
            return nil
        }
        let refreshedAtDate = entry.ts.flatMap(GrokTextUtilities.parseISODate) ?? now
        let refreshedAt = GrokTextUtilities.isoString(refreshedAtDate)
        let resetAt = periodEndDate.map(GrokTextUtilities.isoString) ?? periodEnd
        let windowSeconds = periodDurationSeconds(start: periodStartDate, end: periodEndDate)

        if isWeekly {
            return GrokUsageSnapshot(
                usageKind: "weekly_limit",
                weeklyLimitUsedPercent: GrokTextUtilities.clampedPercent(used),
                weeklyLimitUsedDisplay: "\(GrokTextUtilities.compactPercent(used))%",
                prepaidBalanceUSD: config.prepaidBalance.map { abs($0.val) / 100 },
                resetAt: resetAt,
                weeklyResetAt: resetAt,
                nextResetAt: resetAt,
                periodStartAt: periodStartDate.map(GrokTextUtilities.isoString) ?? periodStart,
                periodEndAt: resetAt,
                limitWindowSeconds: windowSeconds ?? 7 * 24 * 60 * 60,
                planLabel: entry.ctx?.subscriptionTier,
                refreshedAt: refreshedAt,
                confidence: "observed"
            )
        }

        return GrokUsageSnapshot(
            usageKind: "subscription_credits",
            creditsUsedPercent: GrokTextUtilities.clampedPercent(used),
            creditsUsedDisplay: "\(GrokTextUtilities.compactPercent(used))%",
            prepaidBalanceUSD: config.prepaidBalance.map { abs($0.val) / 100 },
            resetAt: resetAt,
            periodStartAt: periodStartDate.map(GrokTextUtilities.isoString) ?? periodStart,
            periodEndAt: resetAt,
            limitWindowSeconds: windowSeconds ?? 30 * 24 * 60 * 60,
            planLabel: entry.ctx?.subscriptionTier,
            refreshedAt: refreshedAt,
            confidence: "observed"
        )
    }

    private static func mostRecentUsagePercent(
        before index: Int,
        in entries: [BillingLogEntry],
        matchingPeriodOf entry: BillingLogEntry
    ) -> Double? {
        guard index > entries.startIndex,
              let targetConfig = entry.ctx?.config else {
            return nil
        }

        for previous in entries[..<index].reversed() {
            guard previous.messageContainsBillingConfig,
                  let previousConfig = previous.ctx?.config,
                  sameBillingPeriod(previousConfig, targetConfig),
                  let usage = previousConfig.creditUsagePercent else {
                continue
            }
            return usage
        }
        return nil
    }

    private static func sameBillingPeriod(_ lhs: BillingConfig, _ rhs: BillingConfig) -> Bool {
        let lhsStart = GrokTextUtilities.firstNonEmpty(lhs.currentPeriod?.start, lhs.billingPeriodStart)
        let lhsEnd = GrokTextUtilities.firstNonEmpty(lhs.currentPeriod?.end, lhs.billingPeriodEnd)
        let rhsStart = GrokTextUtilities.firstNonEmpty(rhs.currentPeriod?.start, rhs.billingPeriodStart)
        let rhsEnd = GrokTextUtilities.firstNonEmpty(rhs.currentPeriod?.end, rhs.billingPeriodEnd)

        guard lhsStart != nil || lhsEnd != nil,
              rhsStart != nil || rhsEnd != nil else {
            return false
        }
        return lhsStart == rhsStart && lhsEnd == rhsEnd
    }

    private static func periodDurationSeconds(start: Date?, end: Date?) -> Double? {
        guard let start, let end, end > start else { return nil }
        return end.timeIntervalSince(start)
    }

    private struct BillingLogEntry: Decodable {
        let ts: String?
        let msg: String?
        let ctx: BillingContext?

        var messageContainsBillingConfig: Bool {
            msg?.localizedCaseInsensitiveContains("billing: fetched credits config") == true
        }
    }

    private struct BillingContext: Decodable {
        let config: BillingConfig?
        let subscriptionTier: String?
    }

    // Grok's proto stores USD cents and omits `val` for an explicit zero.
    private struct BillingCent: Decodable {
        let val: Double
        private enum CodingKeys: String, CodingKey { case val }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if !container.contains(.val) {
                val = 0
            } else if let number = try? container.decode(Double.self, forKey: .val), number.isFinite {
                val = number
            } else if let text = try? container.decode(String.self, forKey: .val),
                      let number = Double(text), number.isFinite {
                val = number
            } else {
                throw DecodingError.dataCorruptedError(forKey: .val, in: container,
                                                       debugDescription: "Invalid Grok credit cents")
            }
        }
    }

    private struct BillingConfig: Decodable {
        let creditUsagePercent: Double?
        let prepaidBalance: BillingCent?
        let currentPeriod: BillingPeriod?
        let billingPeriodStart: String?
        let billingPeriodEnd: String?

        private enum CodingKeys: String, CodingKey {
            case creditUsagePercent
            case prepaidBalance
            case currentPeriod
            case billingPeriodStart
            case billingPeriodEnd
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            creditUsagePercent = Self.decodeFlexibleDouble(container, .creditUsagePercent)
            prepaidBalance = try? container.decode(BillingCent.self, forKey: .prepaidBalance)
            currentPeriod = try container.decodeIfPresent(BillingPeriod.self, forKey: .currentPeriod)
            billingPeriodStart = try container.decodeIfPresent(String.self, forKey: .billingPeriodStart)
            billingPeriodEnd = try container.decodeIfPresent(String.self, forKey: .billingPeriodEnd)
        }

        private static func decodeFlexibleDouble(
            _ container: KeyedDecodingContainer<CodingKeys>,
            _ key: CodingKeys
        ) -> Double? {
            if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
                return value
            }
            guard let string = try? container.decodeIfPresent(String.self, forKey: key) else {
                return nil
            }
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private struct BillingPeriod: Decodable {
        let type: String?
        let start: String?
        let end: String?
    }
}

