import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OpenRouterKeyResponse

/// OpenRouter API response structures for the /api/v1/auth/key endpoint
/// See: https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key
struct OpenRouterKeyResponse: Codable {
    let data: OpenRouterKeyData?
}


// MARK: - OpenRouterKeyData

struct OpenRouterKeyData: Codable {
    let label: String?
    let usage: Double?        // Total USD spent
    let limit: Double?        // USD limit (null = unlimited)
    let limitRemaining: Double?
    /// `daily`, `weekly` or `monthly`; `nil` for a limit that never resets.
    let limitReset: String?
    let usageDaily: Double?
    let usageWeekly: Double?
    let usageMonthly: Double?
    let isFreeTier: Bool?
    let isManagementKey: Bool?
    /// The older name for `isManagementKey`.
    let isProvisioningKey: Bool?
    let rateLimit: OpenRouterRateLimit?

    init(
        label: String? = nil,
        usage: Double? = nil,
        limit: Double? = nil,
        limitRemaining: Double? = nil,
        limitReset: String? = nil,
        usageDaily: Double? = nil,
        usageWeekly: Double? = nil,
        usageMonthly: Double? = nil,
        isFreeTier: Bool? = nil,
        isManagementKey: Bool? = nil,
        isProvisioningKey: Bool? = nil,
        rateLimit: OpenRouterRateLimit? = nil
    ) {
        self.label = label
        self.usage = usage
        self.limit = limit
        self.limitRemaining = limitRemaining
        self.limitReset = limitReset
        self.usageDaily = usageDaily
        self.usageWeekly = usageWeekly
        self.usageMonthly = usageMonthly
        self.isFreeTier = isFreeTier
        self.isManagementKey = isManagementKey
        self.isProvisioningKey = isProvisioningKey
        self.rateLimit = rateLimit
    }

    enum CodingKeys: String, CodingKey {
        case label
        case usage
        case limit
        case limitRemaining = "limit_remaining"
        case limitReset = "limit_reset"
        case usageDaily = "usage_daily"
        case usageWeekly = "usage_weekly"
        case usageMonthly = "usage_monthly"
        case isFreeTier = "is_free_tier"
        case isManagementKey = "is_management_key"
        case isProvisioningKey = "is_provisioning_key"
        case rateLimit = "rate_limit"
    }
}


// MARK: - OpenRouterRateLimit

struct OpenRouterRateLimit: Codable {
    let requests: Int?
    let interval: String?
}


// MARK: - OpenRouterCreditsResponse

/// `GET /api/v1/credits`: everything bought and spent on the account. Only a
/// management key may read it.
struct OpenRouterCreditsResponse: Codable {
    let data: OpenRouterCredits?
}


// MARK: - OpenRouterCredits

struct OpenRouterCredits: Codable, Equatable {
    let totalCredits: Double
    let totalUsage: Double

    enum CodingKeys: String, CodingKey {
        case totalCredits = "total_credits"
        case totalUsage = "total_usage"
    }
}


// MARK: - OpenRouterLimitPeriod

/// How often an OpenRouter key's spending cap starts over: at midnight UTC,
/// with weeks running Monday to Sunday.
enum OpenRouterLimitPeriod {
    case daily
    case weekly
    case monthly
    case never

    init(_ rawValue: String?) {
        switch rawValue?.lowercased() {
        case "daily": self = .daily
        case "weekly": self = .weekly
        case "monthly": self = .monthly
        default: self = .never
        }
    }

    var windowKind: QuotaWindowKind {
        switch self {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .never: .custom
        }
    }

    var subtitle: String {
        switch self {
        case .daily: "Daily spending cap on this API key"
        case .weekly: "Weekly spending cap on this API key"
        case .monthly: "Monthly spending cap on this API key"
        case .never: "Spending cap on this API key"
        }
    }

    func usage(in key: OpenRouterKeyData) -> Double? {
        switch self {
        case .daily: key.usageDaily
        case .weekly: key.usageWeekly
        case .monthly: key.usageMonthly
        case .never: key.usage
        }
    }

    func nextReset(after now: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        guard let utc = TimeZone(identifier: "UTC") else { return nil }
        calendar.timeZone = utc
        switch self {
        case .daily:
            return calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime)
        case .weekly:
            // Weekday 2 is Monday in the Gregorian calendar.
            return calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0, weekday: 2), matchingPolicy: .nextTime)
        case .monthly:
            return calendar.nextDate(after: now, matching: DateComponents(day: 1, hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime)
        case .never:
            return nil
        }
    }
}

