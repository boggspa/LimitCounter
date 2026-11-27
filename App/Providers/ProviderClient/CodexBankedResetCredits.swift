import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Codex banked reset credits

/// Parses the two endpoints behind the Codex app's "Usage limit resets"
/// panel.
///
/// `GET /wham/rate-limit-reset-credits` lists the credits themselves
/// (`{credits: [{id, reset_type, status, granted_at, expires_at, title,
/// description}], available_count, total_earned_count, ...}`) and
/// `GET /wham/rate-limit-reset-credits/history` the granted/used events
/// (`{events: [{id, kind, occurred_at}], window_start, as_of, next_cursor}`)
/// for the last thirty days. Both are read with `JSONSerialization` so an
/// extra or renamed field never blanks the meter.
nonisolated enum CodexResetCreditsParser {
    struct Details: Equatable {
        let credits: [QuotaResetCredit]
        let availableCount: Int
        let earnedCount: Int?
    }

    static func parseDetails(_ data: Data) throws -> Details {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Codex reset credits were not a JSON object.")
        }
        let credits = (root["credits"] as? [[String: Any]] ?? []).compactMap { item -> QuotaResetCredit? in
            guard let id = string(item["id"] ?? item["credit_id"]) else { return nil }
            return QuotaResetCredit(
                id: id,
                status: string(item["status"]),
                grantedAt: parseDate(string(item["granted_at"] ?? item["created_at"])),
                expiresAt: parseDate(string(item["expires_at"])),
                title: string(item["title"]),
                note: string(item["description"]) ?? string(item["reset_type"])
            )
        }
        let availableCount = integer(root["available_count"])
            ?? credits.filter(\.isAvailable).count
        return Details(
            credits: credits,
            availableCount: availableCount,
            earnedCount: integer(root["total_earned_count"])
        )
    }

    static func parseHistory(_ data: Data) throws -> [QuotaResetCreditEvent] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Codex reset history was not a JSON object.")
        }
        let events = (root["events"] as? [[String: Any]] ?? []).compactMap { item -> QuotaResetCreditEvent? in
            guard let id = string(item["id"]),
                  let rawKind = string(item["kind"])?.lowercased(),
                  let occurredAt = parseDate(string(item["occurred_at"])) else {
                return nil
            }
            let kind: QuotaResetCreditEventKind
            switch rawKind {
            case "granted", "received", "earned":
                kind = .granted
            case "used", "redeemed", "consumed":
                kind = .used
            case "expired":
                kind = .expired
            default:
                return nil
            }
            return QuotaResetCreditEvent(id: id, kind: kind, occurredAt: occurredAt)
        }
        return events.sorted { $0.occurredAt > $1.occurredAt }
    }

    static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds > 1_000_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}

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

struct CodexRateLimit: Decodable {
    let primaryWindow: CodexWindow?
    let secondaryWindow: CodexWindow?

    enum CodingKeys: String, CodingKey {
        case primaryWindow = "primary_window"
        case secondaryWindow = "secondary_window"
    }
}

struct CodexAdditionalRateLimit: Decodable {
    let limitName: String?
    let meteredFeature: String?
    let rateLimit: CodexRateLimit?

    enum CodingKeys: String, CodingKey {
        case limitName = "limit_name"
        case meteredFeature = "metered_feature"
        case rateLimit = "rate_limit"
    }

    var displayName: String {
        let rawName = limitName ?? meteredFeature ?? "Additional Codex"
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Additional Codex" : trimmed
    }
}

struct CodexWindow: Decodable {
    let usedPercent: Double
    let limitWindowSeconds: Int
    let resetAfterSeconds: Int
    let resetAt: Int

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case limitWindowSeconds = "limit_window_seconds"
        case resetAfterSeconds = "reset_after_seconds"
        case resetAt = "reset_at"
    }
}

struct CodexCredits: Decodable {
    let balance: Double?

    enum CodingKeys: String, CodingKey {
        case balance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let numericBalance = try? container.decodeIfPresent(Double.self, forKey: .balance) {
            balance = numericBalance
        } else if let stringBalance = try? container.decodeIfPresent(String.self, forKey: .balance) {
            balance = Double(stringBalance)
        } else {
            balance = nil
        }
    }
}

