import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - cachedTokenPlanReading

func cachedTokenPlanReading(
    from fields: [String: String],
    resetDatePolicy: TokenPlanResetDatePolicy,
    defaultMeterPeriod: TokenPlanMeterPeriod,
    now: Date
) -> TokenPlanWebReading? {
    let usedPercent = nonnegativePercent(fields[SpendProviderCredentialField.tokenPlanCachedUsedPercent])
    let planName = normalizedTokenPlanName(
        fields[SpendProviderCredentialField.tokenPlanCachedPlanName]
    )
    // The recorded period, if the import saw one. A reading cached before the
    // period was recorded keeps nil rather than being stamped with the
    // provider's default: that default can change — Qwen's just did — and a
    // fabricated period is indistinguishable from an observed one downstream.
    // The reset window below still falls back to the default, because capping a
    // monthly plan's cached reset at eight days would silently drop it.
    let recordedPeriod = fields[SpendProviderCredentialField.tokenPlanCachedMeterPeriod]
        .flatMap(TokenPlanMeterPeriod.init(rawValue:))
    let periodEnd = acceptedTokenPlanResetDate(
        ProviderDateParser.parse(fields[SpendProviderCredentialField.tokenPlanCachedResetAt]),
        policy: resetDatePolicy,
        meterPeriod: recordedPeriod ?? defaultMeterPeriod,
        now: now
    )
    let reading = TokenPlanWebReading(
        quotaUsedPercent: usedPercent,
        planName: planName,
        remainingDays: nil,
        periodEnd: periodEnd,
        meterPeriod: recordedPeriod
    )
    return reading.isEmpty ? nil : reading
}


// MARK: - acceptedTokenPlanResetDate

func acceptedTokenPlanResetDate(
    _ candidate: Date?,
    policy: TokenPlanResetDatePolicy,
    meterPeriod: TokenPlanMeterPeriod,
    now: Date
) -> Date? {
    guard let candidate else { return nil }
    guard policy == .usageResetOnly else { return candidate }
    let latestBelievableReset = now.addingTimeInterval(meterPeriod.maximumResetLeadTime)
    return candidate > now && candidate <= latestBelievableReset ? candidate : nil
}


// MARK: - normalizedTokenPlanName

func normalizedTokenPlanName(_ value: String?) -> String? {
    guard var name = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !name.isEmpty else {
        return nil
    }
    while name.range(
        of: #"\bPlan\s+Plan$"#,
        options: [.regularExpression, .caseInsensitive]
    ) != nil {
        name = name.replacingOccurrences(
            of: #"\s+Plan$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }
    return name.isEmpty ? nil : name
}


// MARK: - nonnegativePercent

func nonnegativePercent(_ value: String?) -> Double? {
    guard let result = nonnegativeDouble(value), result <= 100 else { return nil }
    return result
}

