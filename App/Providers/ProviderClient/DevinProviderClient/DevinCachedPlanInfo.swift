import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Devin Provider Client

// MARK: - DevinCachedPlanInfo

struct DevinCachedPlanInfo: Decodable {
    let planName: String
    let startTimestamp: Int
    let endTimestamp: Int
    let usage: DevinUsageSummary?
    let quotaUsage: DevinQuotaUsage?
    let hasBillingWritePermissions: Bool?
    let gracePeriodStatus: Int?
    let teamsTier: Int?
    let hideDailyQuota: Bool
    let hideWeeklyQuota: Bool
    let accountIdentityText: String?

    enum CodingKeys: String, CodingKey {
        case planName
        case startTimestamp
        case endTimestamp
        case usage
        case quotaUsage
        case hasBillingWritePermissions
        case gracePeriodStatus
        case teamsTier
        case hideDailyQuota
        case hideWeeklyQuota
        case accountIdentityText
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planName = (try? container.decodeIfPresent(String.self, forKey: .planName)) ?? "Unknown"
        startTimestamp = (try? container.decodeIfPresent(Int.self, forKey: .startTimestamp)) ?? 0
        endTimestamp = (try? container.decodeIfPresent(Int.self, forKey: .endTimestamp)) ?? 0
        hasBillingWritePermissions = try? container.decodeIfPresent(Bool.self, forKey: .hasBillingWritePermissions)
        gracePeriodStatus = try? container.decodeIfPresent(Int.self, forKey: .gracePeriodStatus)
        teamsTier = try? container.decodeIfPresent(Int.self, forKey: .teamsTier)
        accountIdentityText = try? container.decodeIfPresent(String.self, forKey: .accountIdentityText)
        hideDailyQuota = (try? container.decodeIfPresent(Bool.self, forKey: .hideDailyQuota)) ?? false
        hideWeeklyQuota = (try? container.decodeIfPresent(Bool.self, forKey: .hideWeeklyQuota)) ?? false
        
        if let qUsage = try? container.decodeIfPresent(DevinQuotaUsage.self, forKey: .quotaUsage) {
            quotaUsage = qUsage
        } else {
            quotaUsage = try? DevinQuotaUsage(from: decoder)
        }
        
        if let u = try? container.decodeIfPresent(DevinUsageSummary.self, forKey: .usage) {
            usage = u
        } else {
            usage = try? DevinUsageSummary(from: decoder)
        }
    }
}

struct DevinStateSnapshot {
    let planInfo: DevinCachedPlanInfo
    let localMetadata: DevinLocalMetadata?
    /// When the editor last wrote `state.vscdb`. Only the Devin/Windsurf
    /// editor refreshes this cache — on launch, and when its settings panel is
    /// reopened — so this, not the read time, is how fresh the numbers are.
    let cachedAt: Date?

    init(
        planInfo: DevinCachedPlanInfo,
        localMetadata: DevinLocalMetadata?,
        cachedAt: Date? = nil
    ) {
        self.planInfo = planInfo
        self.localMetadata = localMetadata
        self.cachedAt = cachedAt
    }
}

struct DevinLocalMetadata {
    let spaceCount: Int?
    let resourceLinkCount: Int?
    let latestSpaceAccessDate: Date?
    let lastSessionDate: Date?
}

struct DevinUsageSummary: Decodable {
    let duration: Int
    let messages: Int
    let flowActions: Int
    let flexCredits: Int
    let usedMessages: Int
    let usedFlowActions: Int
    let usedFlexCredits: Int
    let remainingMessages: Int?
    let remainingFlowActions: Int?
    let remainingFlexCredits: Int?
}

struct DevinQuotaUsage: Decodable {
    let dailyRemainingPercent: Int?
    let weeklyRemainingPercent: Int?
    let overageBalanceMicros: Int?
    let dailyResetAtUnix: Int?
    let weeklyResetAtUnix: Int?

    enum CodingKeys: String, CodingKey {
        case dailyRemainingPercent = "dailyRemainingPercent"
        case weeklyRemainingPercent = "weeklyRemainingPercent"
        case overageBalanceMicros = "overageBalanceMicros"
        case dailyResetAtUnix = "dailyResetAtUnix"
        case weeklyResetAtUnix = "weeklyResetAtUnix"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Try camelCase first, fallback to snake_case equivalent manually if needed
        // (If the JSON happens to use snake_case keys in newer builds)
        if let val = try? container.decodeIfPresent(Int.self, forKey: .dailyRemainingPercent) { dailyRemainingPercent = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            dailyRemainingPercent = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "daily_remaining_percent")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .weeklyRemainingPercent) { weeklyRemainingPercent = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            weeklyRemainingPercent = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "weekly_remaining_percent")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .overageBalanceMicros) { overageBalanceMicros = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            overageBalanceMicros = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "overage_balance_micros")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .dailyResetAtUnix) { dailyResetAtUnix = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            dailyResetAtUnix = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "daily_reset_at_unix")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .weeklyResetAtUnix) { weeklyResetAtUnix = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            weeklyResetAtUnix = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "weekly_reset_at_unix")!)
        }
    }
}

struct DynamicKey: CodingKey {
    var stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { return nil }
    init?(intValue: Int) { return nil }
}

struct CursorLocalStateSnapshot {
    let accessToken: String?
    let cachedEmail: String?
    let membershipType: String?
    let signUpType: String?
    let authSubject: String?
    let sessionExpiry: Date?
    let uniqueCursorUserID: String?
    let aiTrackingDayCount30d: Int
    let composerSuggestedLines30d: Int
    let composerAcceptedLines30d: Int
    let tabSuggestedLines30d: Int
    let tabAcceptedLines30d: Int
    let dailyStats: [CursorDailyStat]
    let recentCommit: CursorRecentCommitMetadata?
}

struct CursorDailyStat {
    let date: Date
    let tabSuggestedLines: Int
    let tabAcceptedLines: Int
    let composerSuggestedLines: Int
    let composerAcceptedLines: Int

    var numRequests: Double {
        Double(tabSuggestedLines + composerSuggestedLines)
    }

    init?(json: [String: Any]) {
        guard let rawDate = json["date"] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: rawDate) else { return nil }

        self.date = date
        self.tabSuggestedLines = CursorRecentCommitMetadata.intValue(json["tabSuggestedLines"])
        self.tabAcceptedLines = CursorRecentCommitMetadata.intValue(json["tabAcceptedLines"])
        self.composerSuggestedLines = CursorRecentCommitMetadata.intValue(json["composerSuggestedLines"])
        self.composerAcceptedLines = CursorRecentCommitMetadata.intValue(json["composerAcceptedLines"])
    }
}

struct CursorRecentCommitMetadata {
    let aiPercentage: Double?

    init?(json: [String: Any]) {
        self.aiPercentage = CursorRecentCommitMetadata.doubleValue(json["aiPercentage"])
        if aiPercentage == nil {
            return nil
        }
    }

    static func intValue(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String, let parsed = Int(value) { return parsed }
        return 0
    }

    static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}
