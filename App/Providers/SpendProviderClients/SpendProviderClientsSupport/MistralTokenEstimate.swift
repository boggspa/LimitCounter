import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralTokenEstimate

enum MistralTokenEstimate {
    static let approxCharsPerToken = 4

    /// Matches TaskWraith `estimateTokensFromChars` / Vibe `approx_token_count`.
    static func estimateTokensFromChars(_ charCount: Int) -> Int {
        guard charCount > 0 else { return 0 }
        return Int(ceil(Double(charCount) / Double(approxCharsPerToken)))
    }

    static func estimateUsage(
        model: String?,
        promptChars: Int,
        responseChars: Int,
        extraOutputChars: Int = 0
    ) -> (inputTokens: Int, outputTokens: Int, totalTokens: Int, costUSD: Double) {
        let rate = MistralModelRate.lookup(model)
        let inputTokens = estimateTokensFromChars(promptChars)
        let outputTokens = estimateTokensFromChars(responseChars + max(extraOutputChars, 0))
        return (
            inputTokens,
            outputTokens,
            inputTokens + outputTokens,
            rate.estimateUSD(inputTokens: inputTokens, outputTokens: outputTokens)
        )
    }
}

