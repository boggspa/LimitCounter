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
    func parseUsageResponse(data: Data, localState: CursorLocalStateSnapshot?) throws -> QuotaSnapshot {
        let now = Date()

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Invalid JSON response")
        }

        print("[CursorProvider] Response JSON: \(json)")

        var windows: [QuotaWindow] = []
        let monthStart = parseResetDate(from: json["startOfMonth"] as? String) ?? {
            if let dateString = json["start_of_month"] as? String {
                return parseResetDate(from: dateString)
            }
            return nil
        }()

        let planName = cursorPlanName(
            from: json["plan"] as? String ?? json["tier"] as? String ?? json["plan_type"] as? String,
            localMembershipType: localState?.membershipType
        )
        let supplemental = cursorSupplementalContent(localState: localState, now: now)
        let stats = supplemental.stats
        let signals = supplemental.signals

        if let modelBlock = firstUsageBlock(in: json) {
            let fastUsed = number(in: modelBlock, keys: ["numRequests", "requestsUsed", "fastRequestsUsed", "premiumRequestsUsed"])
            let fastTotal = number(in: modelBlock, keys: ["numRequestsTotal", "requestLimit", "fastRequestsLimit", "premiumRequestsLimit"])

            if fastUsed > 0 || fastTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Fast Requests",
                        windowKind: .monthly,
                        used: fastUsed,
                        total: fastTotal > 0 ? fastTotal : nil,
                        resetDate: monthStart,
                        unit: "requests",
                        subtitle: "Premium model requests"
                    )
                )
            }

            let tokenUsed = number(in: modelBlock, keys: ["numTokens", "tokensUsed"])
            let tokenTotal = number(in: modelBlock, keys: ["maxTokenUsage", "tokenLimit"])
            if tokenUsed > 0 || tokenTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Token Usage",
                        windowKind: .monthly,
                        used: tokenUsed,
                        total: tokenTotal > 0 ? tokenTotal : nil,
                        resetDate: monthStart,
                        unit: "tokens",
                        subtitle: "Model token usage"
                    )
                )
            }
        }

        if windows.isEmpty {
            // Backward-compatible fallback for older payload shapes.
            let fastUsed = number(in: json, keys: ["fastRequestsUsed", "premiumRequestsUsed"])
            let fastTotal = number(in: json, keys: ["fastRequestsLimit", "premiumRequestsLimit"])
            let fastReset = parseResetDate(from: json["resetDate"] as? String)

            if fastUsed > 0 || fastTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Fast Requests",
                        windowKind: .monthly,
                        used: fastUsed,
                        total: fastTotal > 0 ? fastTotal : nil,
                        resetDate: fastReset,
                        unit: "requests",
                        subtitle: "Premium model requests"
                    )
                )
            }

            let slowUsed = number(in: json, keys: ["slowRequestsUsed", "requestsUsed"])
            if slowUsed > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Slow Requests",
                        windowKind: .monthly,
                        used: slowUsed,
                        total: nil,
                        resetDate: nil,
                        unit: "requests",
                        subtitle: "Unlimited with Pro plan"
                    )
                )
            }
        }

        // Zero-usage placeholder. The API returned success but the user
        // hasn't burned any requests this month (numRequests=0,
        // numTokens=0, and limits often null too on Pro). Without this,
        // the card renders empty under the header — visually
        // indistinguishable from a broken integration. Emit a single
        // labelled window so the user can see "Cursor is connected,
        // just unused yet". We only show this on a recognised plan so
        // we don't paper over genuine misconfigurations.
        if windows.isEmpty, !planName.isEmpty {
            windows.append(
                QuotaWindow(
                    label: "Fast Requests",
                    windowKind: .monthly,
                    used: 0,
                    total: nil,
                    resetDate: monthStart,
                    unit: "requests",
                    subtitle: "No usage yet this month"
                )
            )
        }

        let events = cursorActivityEvents(from: localState)

        return QuotaSnapshot(
            providerID: .cursor,
            displayName: "Cursor",
            planName: planName,
            windows: windows,
            stats: stats,
            signals: signals,
            events: events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: now
        )
    }
    func parseResetDate(from string: String?) -> Date? {
        guard let string = string else { return nil }
        return ISO8601Timestamp.date(from: string)
    }
    func firstUsageBlock(in json: [String: Any]) -> [String: Any]? {
        let prioritizedKeys = [
            "gpt-4",
            "gpt-4o",
            "claude-3.5-sonnet",
            "sonnet",
            "fast",
            "usage"
        ]

        for key in prioritizedKeys {
            if let block = json[key] as? [String: Any] {
                return block
            }
        }

        return json.values.compactMap { $0 as? [String: Any] }.first
    }
    func number(in json: [String: Any], keys: [String]) -> Double {
        for key in keys {
            if let value = json[key] as? Double { return value }
            if let value = json[key] as? Int { return Double(value) }
            if let value = json[key] as? NSNumber { return value.doubleValue }
            if let value = json[key] as? String, let number = Double(value) { return number }
        }
        return 0
    }
    func cursorPlanName(from rawValue: String?, localMembershipType: String?) -> String {
        let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = localMembershipType?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let rawValue = (normalized?.isEmpty == false ? normalized : fallback),
              !rawValue.isEmpty else {
            return "Plan"
        }

        switch rawValue.lowercased() {
        case "pro":
            return "Pro"
        case "pro_plus", "pro plus", "pro-plus", "pro+":
            return "Pro +"
        case "free":
            return "Free"
        case "business":
            return "Business"
        default:
            return rawValue.capitalized
        }
    }
}
