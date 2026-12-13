import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudePlanResolver

nonisolated enum ClaudePlanResolver {
    static func resolve(
        subscriptionType: String?,
        rateLimitTier: String?,
        organizationType: String? = nil
    ) -> ClaudePlanInfo? {
        let subscription = normalized(subscriptionType)
        let tier = normalized(rateLimitTier)
        let organization = normalized(organizationType)
        let combined = [subscription, tier, organization]
            .compactMap { $0 }
            .joined(separator: " ")

        guard !combined.isEmpty else { return nil }

        if combined.contains("max") {
            if combined.contains("20") {
                return ClaudePlanInfo(displayName: "Max x20", isMax: true)
            }
            if combined.contains("5") {
                return ClaudePlanInfo(displayName: "Max x5", isMax: true)
            }
            return ClaudePlanInfo(displayName: "Max", isMax: true)
        }

        if combined.contains("pro") {
            return ClaudePlanInfo(displayName: "Pro", isMax: false)
        }

        if combined.contains("team") {
            return ClaudePlanInfo(displayName: "Team", isMax: false)
        }

        if combined.contains("enterprise") {
            return ClaudePlanInfo(displayName: "Enterprise", isMax: false)
        }

        guard let fallback = subscription ?? organization ?? tier else {
            return nil
        }
        let displayName = fallback
            .replacingOccurrences(of: "claude_", with: "")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
        return ClaudePlanInfo(displayName: displayName, isMax: false)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}


nonisolated struct ClaudeQuotaCredential: Sendable {
    let accessToken: String
    private let subscription: String?
    private let tier: String?

    init(accessToken: String) {
        self.accessToken = accessToken
        subscription = nil
        tier = nil
    }

    init(_ credentials: ClaudeOAuthCredentials) {
        accessToken = credentials.accessToken
        subscription = credentials.rawOAuthDict["subscriptionType"] as? String
        tier = credentials.rawOAuthDict["rateLimitTier"] as? String
    }

    var plan: ClaudePlanInfo? {
        ClaudePlanResolver.resolve(subscriptionType: subscription, rateLimitTier: tier)
    }
}

