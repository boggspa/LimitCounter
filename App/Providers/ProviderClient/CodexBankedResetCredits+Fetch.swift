import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexResetCreditsFetcher

/// Fetches the banked reset credits alongside each Codex usage refresh,
/// re-reading the detail endpoints only when the count changed or the last
/// read is half an hour old.
struct CodexResetCreditsFetcher {
    static let redeemHint = "Redeem it in the Codex app (Settings → Usage & billing) or with /usage in the Codex CLI."

    private static let cacheKeyPrefix = "codex.resetCredits.cache.v1"
    private static let refreshInterval: TimeInterval = 30 * 60
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    private let session: URLSession
    private let defaults: UserDefaults
    private let detailsURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
    private let historyURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/history")!

    init(session: URLSession, defaults: UserDefaults? = nil) {
        self.session = session
        self.defaults = defaults ?? UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    /// Banked credits belong to one ChatGPT account, and every Codex account
    /// refreshes through this fetcher, so each account files its own summary.
    /// One shared entry let a second account show the first account's
    /// credits for up to half an hour, then overwrite them with its own.
    static func cacheKey(forAccountID accountID: String) -> String {
        "\(cacheKeyPrefix).\(accountID)"
    }

    func summary(
        usageCount: Int?,
        accessToken: String,
        accountID: String,
        now: Date = Date()
    ) async -> QuotaResetCreditSummary? {
        let cacheKey = Self.cacheKey(forAccountID: accountID)
        let cached = loadCache(forKey: cacheKey)
        let needsRefresh: Bool
        if let cached {
            needsRefresh = (usageCount != nil && usageCount != cached.availableCount)
                || now.timeIntervalSince(cached.observedAt) >= Self.refreshInterval
        } else {
            needsRefresh = true
        }

        guard needsRefresh else { return cached }

        async let detailsData = fetch(detailsURL, accessToken: accessToken, accountID: accountID)
        async let historyData = fetch(historyURL, accessToken: accessToken, accountID: accountID)
        let details = await detailsData.flatMap { try? CodexResetCreditsParser.parseDetails($0) }
        let history = await historyData.flatMap { try? CodexResetCreditsParser.parseHistory($0) }

        guard details != nil || history != nil || usageCount != nil || cached != nil else {
            return nil
        }

        let fetchedSomething = details != nil || history != nil
        let summary = QuotaResetCreditSummary(
            // The just-read quota surface carries the current total count,
            // not applicable_available_count. Supplemental details can lag a
            // redemption, so they must not resurrect a reset usage says is gone.
            availableCount: usageCount ?? details?.availableCount ?? cached?.availableCount ?? 0,
            earnedCount: details?.earnedCount ?? cached?.earnedCount,
            credits: details?.credits ?? cached?.credits ?? [],
            history: history ?? cached?.history ?? [],
            redeemHint: Self.redeemHint,
            observedAt: fetchedSomething ? now : (cached?.observedAt ?? now)
        )
        if fetchedSomething || usageCount != nil {
            // Keep an authoritative count even if the detail requests fail.
            // Retain the old detail timestamp above so their retry cadence is
            // unchanged; a later missing usage count now falls back to zero.
            saveCache(summary, forKey: cacheKey)
        }
        print("[CodexSessionProvider] Reset credits: \(summary.availableCount) available, \(summary.history.count) history events (details: \(details != nil), history: \(history != nil))")
        return summary
    }

    private func fetch(_ url: URL, accessToken: String, accountID: String) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            print("[CodexSessionProvider] Reset credits endpoint \(url.lastPathComponent) returned HTTP \(http.statusCode)")
            return nil
        }
        return data
    }

    private func loadCache(forKey cacheKey: String) -> QuotaResetCreditSummary? {
        guard let data = defaults.data(forKey: cacheKey) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(QuotaResetCreditSummary.self, from: data)
    }

    private func saveCache(_ summary: QuotaResetCreditSummary, forKey cacheKey: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(summary) else { return }
        defaults.set(data, forKey: cacheKey)
    }
}

