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
    enum SwitchedFallback {
        case savedSession(expiresAt: Date)
        case lastReading(takenAt: Date)
        case none
    }
    /// Absolute dates only: the message feeds the CloudKit status hash, so it
    /// must read the same on every fetch that falls back the same way.
    static func switchedSignal(
        folder: String?,
        currentIsTracked: Bool,
        fallback: SwitchedFallback,
        now: Date
    ) -> QuotaSignal {
        let path = folder.map { Self.abbreviatedHomePath($0) }
        let where_ = path.map { "\($0) is" } ?? "The granted Codex folder is"
        let who = currentIsTracked
            ? "the ChatGPT account another Codex meter here tracks"
            : "a different ChatGPT account"
        let fix = path.map { "Sign it back in with `CODEX_HOME=\($0) codex login`, or grant this account's own folder in Settings." }
            ?? "Sign the folder back in to this account, or grant this account's own folder in Settings."
        let detail: String
        switch fallback {
        case .savedSession(let expiresAt):
            detail = "These meters use this account's saved session, which expires \(stamp(expiresAt))."
        case .lastReading(let takenAt):
            detail = "These meters are this account's reading from \(stamp(takenAt)), kept until each window resets."
        case .none:
            detail = "This account's quota can't be read without showing that account's."
        }
        return QuotaSignal(
            kind: .scheduledReset,
            title: "Codex folder signed in to another account",
            message: "\(where_) now signed in to \(who). \(detail) \(fix)",
            severity: .warning,
            confidence: 1,
            detectedAt: now
        )
    }
    static func abbreviatedHomePath(_ path: String) -> String {
        guard let range = path.range(of: #"^/Users/[^/]+"#, options: .regularExpression) else { return path }
        return "~" + path[range.upperBound...]
    }
    static func stamp(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
    func normalize(payload: CodexUsagePayload, accountID: String) -> QuotaSnapshot {
        let now = Date()
        var aggregateWindows: [QuotaWindow] = []
        var additionalWindows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []

        // The API's primary/secondary positions are not semantic. The
        // account-wide 5-hour allowance is available on Plus and lower plans,
        // while Pro and Pro Lite intentionally receive only a weekly window.
        if shouldDisplayAggregateFiveHourLimit(planType: payload.planType),
           let fiveHour = aggregateFiveHourWindow(in: payload) {
            aggregateWindows.append(
                quotaWindow(
                    from: fiveHour,
                    label: "5H",
                    windowKind: .session,
                    subtitle: "5-hour rolling window"
                )
            )
        }

        if let weekly = aggregateWeeklyWindow(in: payload) {
            aggregateWindows.append(
                quotaWindow(
                    from: weekly,
                    label: "Weekly",
                    windowKind: .weekly,
                    subtitle: "7-day rolling window"
                )
            )
        }

        for additionalLimit in payload.additionalRateLimits {
            guard let rateLimit = additionalLimit.rateLimit else { continue }
            let name = additionalLimit.displayName

            switch additionalLimitKind(for: name) {
            case .spark:
                // Surface the 5-hour "Extra limits" window above the weekly meter so
                // the short rolling allowance is visible first.
                if let fiveHour = fiveHourWindow(in: rateLimit) {
                    additionalWindows.append(
                        quotaWindow(
                            from: fiveHour,
                            label: "⚡ Spark 5H",
                            windowKind: .session,
                            subtitle: "5-hour rolling window"
                        )
                    )
                }

                if let weekly = weeklyWindow(in: rateLimit) {
                    additionalWindows.append(
                        quotaWindow(
                            from: weekly,
                            label: "⚡ Spark Weekly",
                            windowKind: .weekly,
                            subtitle: "7-day usage limit"
                        )
                    )
                }

            case .lunaReserve:
                guard let weekly = weeklyWindow(in: rateLimit) else { continue }
                additionalWindows.append(
                    quotaWindow(
                        from: weekly,
                        label: "🌙 Luna Reserve Weekly",
                        windowKind: .weekly,
                        subtitle: "Separate 7-day Luna Reserve allowance"
                    )
                )

            case nil:
                continue
            }

        }

        if let credits = payload.credits,
           let balance = credits.balance {
            balances.append(
                QuotaBalance(
                    label: "Credits Remaining",
                    amount: balance,
                    unit: "credits",
                    subtitle: "Use credits beyond plan limits"
                )
            )
        }

        return QuotaSnapshot(
            providerID: .openai,
            displayName: "Codex",
            planName: chatGPTPlanName(from: payload.planType),
            windows: aggregateWindows + additionalWindows,
            balances: balances,
            fetchState: .success,
            fetchedAt: now
        )
    }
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
    /// The short rolling "Extra limits" window (the 5-hour allowance) for a
    /// Codex Spark additional limit. Picks the non-weekly window so it can be
    /// surfaced above the weekly meter.
    func fiveHourWindow(in rateLimit: CodexRateLimit) -> CodexWindow? {
         [rateLimit.primaryWindow, rateLimit.secondaryWindow]
             .compactMap { $0 }
             .first { $0.limitWindowSeconds < 6 * 24 * 60 * 60 }
     }
    func chatGPTPlanName(from planType: String?) -> String {
        guard let planType = planType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !planType.isEmpty else {
            return "Plan"
        }

        switch planType.lowercased() {
        case "plus":
            return "Plus"
        case "pro":
            return "Pro"
        case "prolite":
            return "Pro Lite"
        case "go":
            return "Go"
        case "free":
            return "Free"
        default:
            return planType.capitalized
        }
    }
}
