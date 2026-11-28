import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - Double

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}


// MARK: - APIUsageReportLane

/// Serves each account's admin-key cost report with a 15-minute fresh window
/// and a 5-minute backoff after a failure, so the dashboard's refresh bursts
/// stay well inside Anthropic's one-poll-a-minute allowance and the ~5-minute
/// lag before cost data lands. A failure after a successful read serves the
/// last report flagged stale; a failure with nothing cached yields a report
/// that carries the reason, so the row can say why instead of showing zero.
/// Keys are hashed into the cache key and never stored here.
final class APIUsageReportLane: @unchecked Sendable {
    static let shared = APIUsageReportLane()
    static let defaultFreshTTL: TimeInterval = 15 * 60
    static let defaultFailureBackoff: TimeInterval = 5 * 60
    private static let entryRetention: TimeInterval = 24 * 60 * 60

    private struct Entry {
        var report: QuotaAPIUsageReport?
        var fetchedAt: Date?
        var lastFailureAt: Date?
        var lastFailure: String?
        var touchedAt: Date
    }

    private let client: APIUsageReportClient
    private let freshTTL: TimeInterval
    private let failureBackoff: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    init(
        client: APIUsageReportClient = APIUsageReportClient(),
        freshTTL: TimeInterval = APIUsageReportLane.defaultFreshTTL,
        failureBackoff: TimeInterval = APIUsageReportLane.defaultFailureBackoff,
        now: @escaping () -> Date = { Date() }
    ) {
        self.client = client
        self.freshTTL = freshTTL
        self.failureBackoff = failureBackoff
        self.now = now
    }

    /// The snapshot with this account's report attached, or unchanged when
    /// the account stores no admin key for `provider`.
    func attaching(
        _ provider: APIUsageReportProvider,
        to snapshot: QuotaSnapshot,
        credentials: ProviderCredential?
    ) async -> QuotaSnapshot {
        guard let report = await report(for: provider, credentials: credentials) else { return snapshot }
        return snapshot.withAPIUsage(report)
    }

    func report(for provider: APIUsageReportProvider, credentials: ProviderCredential?, userInitiated: Bool = false) async -> QuotaAPIUsageReport? {
        guard let adminKey = APIUsageCredentialField.adminKey(for: provider, in: credentials) else { return nil }
        let projectID = provider == .openai ? APIUsageCredentialField.openAIProjectID(in: credentials) : nil
        let at = now()
        let monthlyPeriod = APIUsagePeriod.utcMonthToDate(now: at)
        let prepaidAmount = provider == .anthropic ? ClaudePrepaidTracking.amount(in: credentials) : nil
        let prepaidText = provider == .anthropic
            ? credentials?.extraFields?[APIUsageCredentialField.anthropicPrepaidAmountUSD]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            : ""
        if !prepaidText.isEmpty && prepaidAmount == nil {
            return Self.failureReport(provider: provider, message: "Enter a non-negative prepaid amount in USD.", period: monthlyPeriod, at: at)
        }
        let prepaidStart = credentials?.extraFields?[APIUsageCredentialField.anthropicPrepaidStartDate]
            .flatMap(ClaudePrepaidTracking.startDate)
        let period: APIUsagePeriod
        if prepaidAmount != nil {
            guard let prepaidStart, prepaidStart <= at else {
                return Self.failureReport(provider: provider, message: "Choose a valid prepaid tracking start date (UTC), no later than today.", period: monthlyPeriod, at: at)
            }
            period = APIUsagePeriod(start: prepaidStart, end: monthlyPeriod.end, nextReset: monthlyPeriod.nextReset)
        } else {
            period = monthlyPeriod
        }
        let scope = "\(projectID ?? "")|\(period.start.timeIntervalSince1970)|\(prepaidAmount == nil ? "monthly" : "prepaid")"
        let key = Self.cacheKey(provider: provider, adminKey: adminKey, projectID: scope)

        lock.lock()
        entries = entries.filter { at.timeIntervalSince($0.value.touchedAt) < Self.entryRetention }
        var entry = entries[key] ?? Entry(touchedAt: at)
        entry.touchedAt = at
        entries[key] = entry
        lock.unlock()

        if let report = entry.report, let fetchedAt = entry.fetchedAt,
           at.timeIntervalSince(fetchedAt) < freshTTL,
           !userInitiated || at.timeIntervalSince(fetchedAt) < 60 {
            return report.withPrepaidAmountUSD(prepaidAmount)
        }
        if let lastFailureAt = entry.lastFailureAt, at.timeIntervalSince(lastFailureAt) < failureBackoff {
            return entry.report?.markedStale().withPrepaidAmountUSD(prepaidAmount)
                ?? Self.failureReport(provider: provider, message: entry.lastFailure ?? APIUsageReportFailure.network.message(for: provider),
                                      period: period, at: at)
        }

        let outcome = await client.fetch(provider: provider, adminKey: adminKey, projectID: projectID, period: period)
        let readAt = now()
        lock.lock()
        defer { lock.unlock() }
        var updated = entries[key] ?? entry
        switch outcome {
        case .success(let reading):
            let report = QuotaAPIUsageReport(
                id: updated.report?.id ?? UUID(),
                label: provider.reportLabel,
                amount: reading.total,
                currency: reading.currency,
                detail: prepaidAmount != nil
                    ? "Spend since \(ClaudePrepaidTracking.dateString(period.start)) (UTC) · Anthropic Console, whole organisation"
                    : Self.detail(provider: provider, projectID: projectID),
                periodStart: period.start,
                periodEnd: period.nextReset,
                fetchedAt: readAt,
                prepaidAmountUSD: prepaidAmount
            )
            updated.report = report
            updated.fetchedAt = readAt
            updated.lastFailureAt = nil
            updated.lastFailure = nil
            entries[key] = updated
            return report
        case .failure(let failure):
            let message = failure.message(for: provider)
            updated.lastFailureAt = readAt
            updated.lastFailure = message
            entries[key] = updated
            return updated.report?.markedStale().withPrepaidAmountUSD(prepaidAmount)
                ?? Self.failureReport(provider: provider, message: message, period: period, at: readAt)
        }
    }

    static func detail(provider: APIUsageReportProvider, projectID: String?) -> String {
        switch provider {
        case .anthropic:
            return "Month to date (UTC) · Anthropic Console cost report"
        case .openai:
            let scope = projectID.map { "project \($0)" } ?? "whole organisation"
            return "Month to date (UTC) · OpenAI costs, \(scope)"
        }
    }

    private static func failureReport(
        provider: APIUsageReportProvider,
        message: String,
        period: APIUsagePeriod,
        at: Date
    ) -> QuotaAPIUsageReport {
        QuotaAPIUsageReport(
            label: provider.reportLabel,
            amount: nil,
            currency: "USD",
            detail: detail(provider: provider, projectID: nil),
            periodStart: period.start,
            periodEnd: period.nextReset,
            fetchedAt: at,
            failureMessage: message
        )
    }

    private static func cacheKey(provider: APIUsageReportProvider, adminKey: String, projectID: String?) -> String {
        let digest = SHA256.hash(data: Data("\(adminKey)\u{0}\(projectID ?? "")".utf8))
        return "\(provider.rawValue)|" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

