import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexSessionProviderClient (extension)

extension CodexSessionProviderClient {

    func quotaWindow(
        from window: CodexWindow,
        label: String,
        windowKind: QuotaWindowKind,
        subtitle: String
    ) -> QuotaWindow {
        let totalSeconds = Double(window.limitWindowSeconds)
        let usedSeconds = totalSeconds * (window.usedPercent / 100.0)
        let resetDate = Date(timeIntervalSince1970: Double(window.resetAt))

        return QuotaWindow(
            label: label,
            windowKind: windowKind,
            used: usedSeconds / 3600.0,
            total: totalSeconds / 3600.0,
            resetDate: resetDate,
            unit: "hrs",
            subtitle: subtitle
        )
    }
    enum CodexAdditionalLimitKind {
        case spark
        case lunaReserve
    }
    func additionalLimitKind(for name: String) -> CodexAdditionalLimitKind? {
        let normalizedName = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if normalizedName.contains("53codexspark") {
            return .spark
        }
        if normalizedName.contains("gptreserve") || normalizedName.contains("lunareserve") {
            return .lunaReserve
        }
        return nil
    }
    func aggregateWeeklyWindow(in payload: CodexUsagePayload) -> CodexWindow? {
        [payload.primaryWindow, payload.secondaryWindow]
            .compactMap { $0 }
            .first { $0.limitWindowSeconds >= 6 * 24 * 60 * 60 }
    }
    func aggregateFiveHourWindow(in payload: CodexUsagePayload) -> CodexWindow? {
        [payload.primaryWindow, payload.secondaryWindow]
            .compactMap { $0 }
            .first { (4 * 60 * 60 ... 6 * 60 * 60).contains($0.limitWindowSeconds) }
    }
    func shouldDisplayAggregateFiveHourLimit(planType: String?) -> Bool {
        guard let planType = planType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !planType.isEmpty else {
            return false
        }
        return planType == "free"
            || planType == "go"
            || planType == "plus"
            || planType.contains("plus")
    }
    func weeklyWindow(in rateLimit: CodexRateLimit) -> CodexWindow? {
         [rateLimit.primaryWindow, rateLimit.secondaryWindow]
             .compactMap { $0 }
             .first { $0.limitWindowSeconds >= 6 * 24 * 60 * 60 }
     }
}
