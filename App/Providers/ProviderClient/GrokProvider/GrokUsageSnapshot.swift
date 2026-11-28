import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Grok Provider

/// Mirrors TaskWraith's `GrokUsageSnapshot` bridge shape.
///
/// The bridge originally reported the older SuperGrok subscription-credit
/// meter (`creditsUsedPercent`). Grok's `/usage` screen now reports a weekly
/// quota, so the decoder accepts both the new weekly fields and the legacy
/// credit fields until every installed TaskWraith build has moved over.
// MARK: - GrokUsageSnapshot
struct GrokUsageSnapshot: Decodable {
    let usageKind: String?
    let weeklyLimitUsedPercent: Double?
    let weeklyUsedPercent: Double?
    let limitUsedPercent: Double?
    let usedPercent: Double?
    let weeklyLimitUsedDisplay: String?
    let weeklyUsedDisplay: String?
    let weeklyLimitLeftPercent: Double?
    let weeklyLeftPercent: Double?
    let limitLeftPercent: Double?
    let remainingPercent: Double?
    let weeklyLimitLeftDisplay: String?
    let weeklyLeftDisplay: String?
    let creditsUsedPercent: Double?
    let creditsUsedDisplay: String?
    var prepaidBalanceUSD: Double?
    let resetAtText: String?
    let weeklyResetAtText: String?
    let nextResetText: String?
    let resetAt: String?
    let weeklyResetAt: String?
    let nextResetAt: String?
    let periodStartAt: String?
    let periodEndAt: String?
    let limitWindowSeconds: Double?
    let planLabel: String?
    let payAsYouGoEnabled: Bool?
    let refreshedAt: String?
    let confidence: String?

    init(
        usageKind: String?,
        weeklyLimitUsedPercent: Double? = nil,
        weeklyUsedPercent: Double? = nil,
        limitUsedPercent: Double? = nil,
        usedPercent: Double? = nil,
        weeklyLimitUsedDisplay: String? = nil,
        weeklyUsedDisplay: String? = nil,
        weeklyLimitLeftPercent: Double? = nil,
        weeklyLeftPercent: Double? = nil,
        limitLeftPercent: Double? = nil,
        remainingPercent: Double? = nil,
        weeklyLimitLeftDisplay: String? = nil,
        weeklyLeftDisplay: String? = nil,
        creditsUsedPercent: Double? = nil,
        creditsUsedDisplay: String? = nil,
        prepaidBalanceUSD: Double? = nil,
        resetAtText: String? = nil,
        weeklyResetAtText: String? = nil,
        nextResetText: String? = nil,
        resetAt: String? = nil,
        weeklyResetAt: String? = nil,
        nextResetAt: String? = nil,
        periodStartAt: String? = nil,
        periodEndAt: String? = nil,
        limitWindowSeconds: Double? = nil,
        planLabel: String? = nil,
        payAsYouGoEnabled: Bool? = nil,
        refreshedAt: String? = nil,
        confidence: String? = nil
    ) {
        self.usageKind = usageKind
        self.weeklyLimitUsedPercent = weeklyLimitUsedPercent
        self.weeklyUsedPercent = weeklyUsedPercent
        self.limitUsedPercent = limitUsedPercent
        self.usedPercent = usedPercent
        self.weeklyLimitUsedDisplay = weeklyLimitUsedDisplay
        self.weeklyUsedDisplay = weeklyUsedDisplay
        self.weeklyLimitLeftPercent = weeklyLimitLeftPercent
        self.weeklyLeftPercent = weeklyLeftPercent
        self.limitLeftPercent = limitLeftPercent
        self.remainingPercent = remainingPercent
        self.weeklyLimitLeftDisplay = weeklyLimitLeftDisplay
        self.weeklyLeftDisplay = weeklyLeftDisplay
        self.creditsUsedPercent = creditsUsedPercent
        self.creditsUsedDisplay = creditsUsedDisplay
        self.prepaidBalanceUSD = prepaidBalanceUSD
        self.resetAtText = resetAtText
        self.weeklyResetAtText = weeklyResetAtText
        self.nextResetText = nextResetText
        self.resetAt = resetAt
        self.weeklyResetAt = weeklyResetAt
        self.nextResetAt = nextResetAt
        self.periodStartAt = periodStartAt
        self.periodEndAt = periodEndAt
        self.limitWindowSeconds = limitWindowSeconds
        self.planLabel = planLabel
        self.payAsYouGoEnabled = payAsYouGoEnabled
        self.refreshedAt = refreshedAt
        self.confidence = confidence
    }

    private enum CodingKeys: String, CodingKey {
        case usageKind
        case weeklyLimitUsedPercent
        case weeklyUsedPercent
        case limitUsedPercent
        case usedPercent
        case weeklyLimitUsedDisplay
        case weeklyUsedDisplay
        case weeklyLimitLeftPercent
        case weeklyLeftPercent
        case limitLeftPercent
        case remainingPercent
        case weeklyLimitLeftDisplay
        case weeklyLeftDisplay
        case creditsUsedPercent
        case creditsUsedDisplay
        case prepaidBalanceUSD
        case resetAtText
        case weeklyResetAtText
        case nextResetText
        case resetAt
        case weeklyResetAt
        case nextResetAt
        case periodStartAt
        case periodEndAt
        case limitWindowSeconds
        case planLabel
        case payAsYouGoEnabled
        case refreshedAt
        case confidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        usageKind = try container.decodeIfPresent(String.self, forKey: .usageKind)
        weeklyLimitUsedPercent = Self.decodeFlexibleDouble(container, .weeklyLimitUsedPercent)
        weeklyUsedPercent = Self.decodeFlexibleDouble(container, .weeklyUsedPercent)
        limitUsedPercent = Self.decodeFlexibleDouble(container, .limitUsedPercent)
        usedPercent = Self.decodeFlexibleDouble(container, .usedPercent)
        weeklyLimitUsedDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyLimitUsedDisplay)
        weeklyUsedDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyUsedDisplay)
        weeklyLimitLeftPercent = Self.decodeFlexibleDouble(container, .weeklyLimitLeftPercent)
        weeklyLeftPercent = Self.decodeFlexibleDouble(container, .weeklyLeftPercent)
        limitLeftPercent = Self.decodeFlexibleDouble(container, .limitLeftPercent)
        remainingPercent = Self.decodeFlexibleDouble(container, .remainingPercent)
        weeklyLimitLeftDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyLimitLeftDisplay)
        weeklyLeftDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyLeftDisplay)
        creditsUsedPercent = Self.decodeFlexibleDouble(container, .creditsUsedPercent)
        creditsUsedDisplay = try container.decodeIfPresent(String.self, forKey: .creditsUsedDisplay)
        prepaidBalanceUSD = Self.decodeFlexibleDouble(container, .prepaidBalanceUSD)
        resetAtText = try container.decodeIfPresent(String.self, forKey: .resetAtText)
        weeklyResetAtText = try container.decodeIfPresent(String.self, forKey: .weeklyResetAtText)
        nextResetText = try container.decodeIfPresent(String.self, forKey: .nextResetText)
        resetAt = try container.decodeIfPresent(String.self, forKey: .resetAt)
        weeklyResetAt = try container.decodeIfPresent(String.self, forKey: .weeklyResetAt)
        nextResetAt = try container.decodeIfPresent(String.self, forKey: .nextResetAt)
        periodStartAt = try container.decodeIfPresent(String.self, forKey: .periodStartAt)
        periodEndAt = try container.decodeIfPresent(String.self, forKey: .periodEndAt)
        limitWindowSeconds = Self.decodeFlexibleDouble(container, .limitWindowSeconds)
        planLabel = try container.decodeIfPresent(String.self, forKey: .planLabel)
        payAsYouGoEnabled = Self.decodeFlexibleBool(container, .payAsYouGoEnabled)
        refreshedAt = try container.decodeIfPresent(String.self, forKey: .refreshedAt)
        confidence = try container.decodeIfPresent(String.self, forKey: .confidence)
    }

    var isObserved: Bool {
        (confidence ?? "observed").lowercased() == "observed"
    }

    var resolvedPlanName: String {
        guard let plan = planLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !plan.isEmpty else {
            return "Grok"
        }
        return plan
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
        let normalized = string
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "<> ").union(.whitespacesAndNewlines))
        return Double(normalized)
    }

    private static func decodeFlexibleBool(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) -> Bool? {
        if let value = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return value
        }
        guard let string = try? container.decodeIfPresent(String.self, forKey: key) else {
            return nil
        }
        switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "enabled", "on", "yes":
            return true
        case "false", "disabled", "off", "no":
            return false
        default:
            return nil
        }
    }
}



