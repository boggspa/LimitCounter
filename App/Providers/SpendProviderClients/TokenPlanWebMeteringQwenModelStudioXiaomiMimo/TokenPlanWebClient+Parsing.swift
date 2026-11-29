import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - TokenPlanWebClient

/// Fetches and renders a token-plan console page with the imported browser
/// session, then parses the visible quota meter. Qwen and MiMo are client-side
/// applications: a plain URLSession request only receives their JavaScript
/// shell and cannot see the values shown in the browser.
/// The rendered path also preserves WebKit local-storage authentication.
extension TokenPlanWebClient {

    static func parse(
        html: String,
        resetDatePolicy: TokenPlanResetDatePolicy = .planEndFallback
    ) -> TokenPlanWebReading? {
        let renderedText = MistralWebSubscriptionClient.normalizedRenderedText(from: html)
        let payloadText = MistralWebSubscriptionClient.normalizedScriptPayloadText(from: html)

        return parse(
            renderedText: renderedText,
            payloadText: payloadText,
            resetDatePolicy: resetDatePolicy
        )
    }

    static func parse(renderedText: String) -> TokenPlanWebReading? {
        return parse(
            renderedText: MistralWebSubscriptionClient.normalizedRenderedText(from: renderedText),
            payloadText: "",
            resetDatePolicy: .planEndFallback
        )
    }

    static func parse(
        renderedText: String,
        payloadText: String,
        resetDatePolicy: TokenPlanResetDatePolicy
    ) -> TokenPlanWebReading? {
        let quotaUsedPercent = firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%\\s*Used", in: renderedText)
            .flatMap { Double($0) }
            ?? firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%\\s*Used", in: payloadText).flatMap { Double($0) }
            ?? firstMatch(pattern: "Used[^0-9%]{0,40}(\\d+(?:\\.\\d+)?)\\s*%", in: renderedText).flatMap { Double($0) }
            ?? firstMatch(pattern: "Used[^0-9%]{0,40}(\\d+(?:\\.\\d+)?)\\s*%", in: payloadText).flatMap { Double($0) }
            ?? firstMatch(pattern: Self.percentAfterResetRowPattern, in: renderedText).flatMap { Double($0) }
            ?? firstMatch(pattern: Self.percentAfterResetRowPattern, in: payloadText).flatMap { Double($0) }
        let remainingDays = firstMatch(pattern: "Remaining\\s*Days?\\s*:?\\s*(\\d+)", in: renderedText)
            .flatMap { Int($0) }
            ?? firstMatch(pattern: "Remaining\\s*Days?\\s*:?\\s*(\\d+)", in: payloadText).flatMap { Int($0) }
        let planName = planName(in: renderedText) ?? planName(in: payloadText)
        let periodEnd = periodEnd(in: renderedText, resetDatePolicy: resetDatePolicy)
            ?? periodEnd(in: payloadText, resetDatePolicy: resetDatePolicy)
        let resetAvailableCount = resetAvailableCount(in: renderedText)
            ?? resetAvailableCount(in: payloadText)
        let meterPeriod = meterPeriod(in: renderedText)

        let reading = TokenPlanWebReading(
            quotaUsedPercent: quotaUsedPercent.flatMap { (0...100).contains($0) ? $0 : nil },
            planName: planName,
            remainingDays: remainingDays,
            periodEnd: periodEnd,
            resetAvailableCount: resetAvailableCount,
            meterPeriod: meterPeriod
        )
        return reading.isEmpty ? nil : reading
    }
}
