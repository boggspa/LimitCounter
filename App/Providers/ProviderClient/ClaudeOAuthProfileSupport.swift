import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeOAuthUsageResponse

struct ClaudeOAuthUsageResponse: Decodable {
    let fiveHour: ClaudeOAuthWindow?
    let sevenDay: ClaudeOAuthWindow?
    let sevenDayOpus: ClaudeOAuthWindow?
    let sevenDayFable: ClaudeOAuthWindow?
    let sevenDaySonnet: ClaudeOAuthWindow?
    let sevenDayOAuthApps: ClaudeOAuthWindow?
    let limits: [ClaudeOAuthLimit]?
    let extraUsage: ClaudeOAuthExtraUsage?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case sevenDayOpus = "seven_day_opus"
        case sevenDayFable = "seven_day_fable"
        case sevenDaySonnet = "seven_day_sonnet"
        case sevenDayOAuthApps = "seven_day_oauth_apps"
        case limits
        case extraUsage = "extra_usage"
    }

    var fableWeeklyWindow: ClaudeOAuthWindow? {
        sevenDayFable
            ?? limits?.first { $0.isFableWeeklyLimit }?.oauthWindow
            ?? sevenDaySonnet
    }
}


// MARK: - ClaudeOAuthProfileResponse

struct ClaudeOAuthProfileResponse: Decodable {
    struct Organization: Decodable {
        let uuid: String?
        let rateLimitTier: String?
        let organizationType: String?

        enum CodingKeys: String, CodingKey {
            case uuid
            case rateLimitTier = "rate_limit_tier"
            case organizationType = "organization_type"
        }
    }

    struct Account: Decodable {
        let uuid: String?
        let emailAddress: String?

        enum CodingKeys: String, CodingKey {
            case uuid
            case emailAddress = "email_address"
        }
    }

    let organization: Organization?
    let account: Account?

    var planInfo: ClaudePlanInfo? {
        ClaudePlanResolver.resolve(
            subscriptionType: nil,
            rateLimitTier: organization?.rateLimitTier,
            organizationType: organization?.organizationType
        )
    }

    /// Who is signed in, hashed. The organisation and account UUIDs are the
    /// stable pair; the email is only a fallback for a response without them.
    /// Nothing identifying is kept: see `ProviderAccountFingerprint`.
    var accountFingerprint: String? {
        let ids = [organization?.uuid, account?.uuid].compactMap { $0 }
        if !ids.isEmpty {
            return ProviderAccountFingerprint.make(providerID: .claude, components: ids)
        }
        if let email = account?.emailAddress {
            return ProviderAccountFingerprint.make(providerID: .claude, components: [email.lowercased()])
        }
        return nil
    }
}


// MARK: - ClaudeOAuthProfileInfo

/// What one profile lookup yields: the plan, and the identity behind it.
nonisolated struct ClaudeOAuthProfileInfo {
    let plan: ClaudePlanInfo?
    let accountFingerprint: String?
    let organizationID: String?
}

