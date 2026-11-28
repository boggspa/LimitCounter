import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CursorProviderClient (extension)

extension CursorProviderClient {
    func parseModernCursorUsage(
        json: [String: Any],
        plan: [String: Any]?,
        bot: [String: Any]?,
        localState: CursorLocalStateSnapshot?
    ) throws -> QuotaSnapshot {
        func number(_ value: Any?) -> Double? {
            let result = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
            return result.flatMap { $0.isFinite ? $0 : nil }
        }
        func date(_ value: Any?) -> Date? {
            if let string = value as? String, let date = ISO8601Timestamp.date(from: string) { return date }
            if let timestamp = value as? [String: Any], let seconds = number(timestamp["seconds"]) {
                return Date(timeIntervalSince1970: seconds + (number(timestamp["nanos"]) ?? 0) / 1_000_000_000)
            }
            return number(value).map { Date(timeIntervalSince1970: $0 / 1000) }
        }

        let planUsage = json["planUsage"] as? [String: Any] ?? [:]
        let planInfo = plan?["planInfo"] as? [String: Any] ?? [:]
        let includedPeriod = (planInfo["includedUsagePeriod"] as? String)?.uppercased()
        let hasWeeklyIncludedPeriod = number(planInfo["includedUsagePeriod"]) == 2
            || includedPeriod == "WEEKLY" || includedPeriod == "INCLUDED_USAGE_PERIOD_WEEKLY"
        // Newly created weekly subscriptions need not have merged old accounts.
        // An explicit weekly plan period also identifies the shared allowance.
        let isUnified = plan?["isMerged"] as? Bool == true || bot?["isUnified"] as? Bool == true
            || hasWeeklyIncludedPeriod
        let planName = cursorPlanName(
            from: planInfo["planName"] as? String ?? bot?["cursorPlanName"] as? String,
            localMembershipType: localState?.membershipType
        )
        let supplemental = cursorSupplementalContent(localState: localState, now: Date())

        if providerID == .x && !isUnified {
            throw ProviderFetchError.parsingError("This session does not report a unified X Subscription. Connect the Cursor account in your X Subscription; legacy plans remain under Cursor and Grok.")
        }
        if providerID == .x, bot?["includedLimitZero"] as? Bool == true,
           (number(planUsage["limit"]) ?? 0) <= 0 {
            throw ProviderFetchError.parsingError("This X Subscription seat reports no included weekly allowance.")
        }
        if providerID == .cursor && isUnified {
            return QuotaSnapshot(
                providerID: .cursor, displayName: "Cursor", planName: planName,
                windows: [], stats: supplemental.stats,
                signals: supplemental.signals + [QuotaSignal(
                    kind: .unexpectedRecovery, title: "Shared allowance is under X",
                    message: "This account uses The X Subscription. Connect X in Providers to track the weekly pool shared by Cursor, Grok and Grok Bot.",
                    severity: .info, announcementEligible: false
                )],
                events: cursorActivityEvents(from: localState), fetchState: .success, fetchedAt: Date()
            )
        }

        let billingResetDate = date(json["billingCycleEnd"] ?? planInfo["billingCycleEnd"])
        let resetDate = isUnified
            ? date(planInfo["includedUsageResetsAt"]) ?? date(bot?["nextResetTimestampUtc"])
            : billingResetDate
        let totalPercent: Double?
        if let limit = number(planUsage["limit"]), limit > 0,
           let used = number(planUsage["includedSpend"]), used >= 0 {
            totalPercent = min(100, max(0, used / limit * 100))
        } else {
            totalPercent = number(planUsage["totalPercentUsed"])
                ?? (isUnified && bot?["isUnified"] as? Bool == true ? number(bot?["usagePercent"]) : nil)
        }

        var windows: [QuotaWindow] = []

        if let total = totalPercent, total >= 0 {
            windows.append(
                QuotaWindow(
                    label: isUnified ? "Shared Weekly" : "Included in \(planName)",
                    windowKind: isUnified ? .weekly : .monthly,
                    used: total,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: isUnified ? "Shared by Cursor, Grok and Grok Bot" : "Total plan usage this cycle"
                )
            )
        }
        if !isUnified, let auto = number(planUsage["autoPercentUsed"]) {
            windows.append(
                QuotaWindow(
                    label: "Auto + Composer",
                    windowKind: .monthly,
                    used: auto,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: "Agent / Composer usage"
                )
            )
        }
        if !isUnified, let api = number(planUsage["apiPercentUsed"]) {
            windows.append(
                QuotaWindow(
                    label: "API",
                    windowKind: .monthly,
                    used: api,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: "API model usage"
                )
            )
        }

        // A legacy Bot grant is a separate weekly meter on the Cursor account.
        // Unified Bot usage is already in the X pool and must not be duplicated.
        if !isUnified, let used = number(bot?["usagePercent"]), used >= 0,
           bot?["includedLimitZero"] as? Bool != true {
            windows.append(QuotaWindow(
                label: "Grok Bot Weekly", windowKind: .weekly,
                used: used, total: 100, resetDate: date(bot?["nextResetTimestampUtc"]), unit: "%",
                subtitle: "Legacy Grok Bot allowance billed through Cursor"
            ))
        }

        // Paid additional usage keeps its monthly billing reset even when the
        // included pool resets weekly. Amounts from this surface are cents.
        var balances: [QuotaBalance] = []
        if let spend = json["spendLimitUsage"] as? [String: Any] {
            let individualLimit = number(spend["individualLimit"]) ?? 0
            let individualRemaining = number(spend["individualRemaining"]) ?? 0
            if individualLimit > 0 {
                let usedCents = max(0, individualLimit - individualRemaining)
                balances.append(
                    QuotaBalance(
                        label: isUnified ? "Additional Usage Budget" : "On-Demand Spend",
                        amount: individualRemaining / 100.0,
                        unit: "USD",
                        subtitle: "\((usedCents / 100).compactString) of \((individualLimit / 100).compactString) USD on-demand used",
                        resetDate: billingResetDate
                    )
                )
            }
        }

        guard !windows.isEmpty else {
            throw ProviderFetchError.parsingError("The dashboard did not report a measured usage percentage. Refresh the connected session and try again.")
        }

        let events = cursorActivityEvents(from: localState)

        return QuotaSnapshot(
            providerID: providerID,
            displayName: providerID.displayName,
            planName: planName,
            windows: windows,
            stats: providerID == .x ? [] : supplemental.stats,
            balances: balances,
            signals: supplemental.signals,
            events: providerID == .x ? [] : events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: Date()
        )
    }
}
