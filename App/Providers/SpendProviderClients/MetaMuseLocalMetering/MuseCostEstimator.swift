import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseCostEstimator

enum MuseCostEstimator {
    /// Muse billable formula matching MuseUsage.ts session.jsonl metering:
    /// cache-read is priced at the cached rate and subtracted from billable input
    /// when cache-read is known.
    ///
    /// `cacheCreation` is for TaskWraith journaled Muse rows
    /// (`estimateUsageRecordCostUsd` / RemoteModelUsageProjection). When > 0 it adds
    /// `cacheCreation/1e6 * rate.inputUsdPerMillion` on top of the Muse session formula.
    /// Live Muse session metering should pass 0 (MuseUsage.ts does not price cache write).
    static func estimateUSD(
        input: Double,
        output: Double,
        cacheRead: Double,
        cacheCreation: Double = 0,
        rate: MuseModelRate
    ) -> Double {
        let inputTokens = nonNegative(input)
        let outputTokens = nonNegative(output)
        let cacheReadTokens = nonNegative(cacheRead)
        let cacheCreationTokens = nonNegative(cacheCreation)
        let billableInput = cacheReadTokens > 0
            ? max(0, inputTokens - cacheReadTokens)
            : inputTokens
        var usd = billableInput / 1_000_000 * rate.inputUsdPerMillion
            + cacheReadTokens / 1_000_000 * rate.cachedUsdPerMillion
            + outputTokens / 1_000_000 * rate.outputUsdPerMillion
        if cacheCreationTokens > 0 {
            usd += cacheCreationTokens / 1_000_000 * rate.inputUsdPerMillion
        }
        return usd.isFinite ? usd : 0
    }

    private static func nonNegative(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 0
    }
}

