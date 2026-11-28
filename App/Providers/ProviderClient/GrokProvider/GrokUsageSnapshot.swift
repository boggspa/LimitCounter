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

nonisolated enum GrokUsageWindowMapper {
    static func usageCreditBalances(from snapshot: GrokUsageSnapshot) -> [QuotaBalance] {
        guard snapshot.isObserved, let amount = snapshot.prepaidBalanceUSD,
              amount.isFinite, amount >= 0 else { return [] }
        return [QuotaBalance(label: "Usage Credits", amount: amount, unit: "USD",
                             subtitle: "Remaining purchased credits reported by Grok")]
    }

    static func quotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard snapshot.isObserved else { return nil }
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        if usageKind.contains("weekly") {
            return weeklyQuotaWindow(from: snapshot, now: now)
        }
        if usageKind.contains("credit") {
            return legacyCreditWindow(from: snapshot, now: now)
        }
        if let weeklyWindow = weeklyQuotaWindow(from: snapshot, now: now) {
            return weeklyWindow
        }
        return legacyCreditWindow(from: snapshot, now: now)
    }

    static func weeklyQuotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        let resetText = firstNonEmpty(
            snapshot.weeklyResetAtText,
            snapshot.nextResetText,
            snapshot.resetAtText
        )
        let hasWeeklySignal = usageKind.contains("weekly")
            || snapshot.weeklyLimitUsedPercent != nil
            || snapshot.weeklyUsedPercent != nil
            || snapshot.limitUsedPercent != nil
            || snapshot.usedPercent != nil
            || snapshot.weeklyLimitUsedDisplay?.isEmpty == false
            || snapshot.weeklyUsedDisplay?.isEmpty == false
            || snapshot.weeklyLimitLeftPercent != nil
            || snapshot.weeklyLeftPercent != nil
            || snapshot.limitLeftPercent != nil
            || snapshot.remainingPercent != nil
            || snapshot.weeklyLimitLeftDisplay?.isEmpty == false
            || snapshot.weeklyLeftDisplay?.isEmpty == false
            || resetText?.localizedCaseInsensitiveContains("weekly") == true
        guard hasWeeklySignal else { return nil }

        let directUsed = firstFinite(
            snapshot.weeklyLimitUsedPercent,
            snapshot.weeklyUsedPercent,
            snapshot.limitUsedPercent,
            snapshot.usedPercent,
            parsePercent(firstNonEmpty(snapshot.weeklyLimitUsedDisplay, snapshot.weeklyUsedDisplay))
        )
        let left = firstFinite(
            snapshot.weeklyLimitLeftPercent,
            snapshot.weeklyLeftPercent,
            snapshot.limitLeftPercent,
            snapshot.remainingPercent,
            parsePercent(firstNonEmpty(snapshot.weeklyLimitLeftDisplay, snapshot.weeklyLeftDisplay))
        )

        let usedPercent: Double
        if let directUsed {
            usedPercent = clampedPercent(directUsed)
        } else if let left {
            usedPercent = clampedPercent(100 - left)
        } else {
            return nil
        }

        let resetDate = parseResetDate(
            iso: firstNonEmpty(snapshot.weeklyResetAt, snapshot.nextResetAt, snapshot.resetAt),
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )
        if let resetDate, resetDate < now.addingTimeInterval(-5 * 60) {
            return nil
        }

        return QuotaWindow(
            label: "Weekly",
            windowKind: .weekly,
            used: usedPercent,
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Weekly limit resets \(formatResetText($0))" } ?? "Grok weekly usage limit"
        )
    }

    static func legacyCreditWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard let percent = firstFinite(
            snapshot.creditsUsedPercent,
            parsePercent(snapshot.creditsUsedDisplay)
        ) else {
            return nil
        }

        let resetText = snapshot.resetAtText
        let resetDate = parseResetDate(
            iso: snapshot.resetAt,
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )

        // The old monthly credit snapshot can remain on disk after Grok has
        // switched to weekly quota output. Avoid rendering an expired legacy
        // "Credits" row as if it were current data.
        if let resetDate, resetDate < now {
            return nil
        }
        guard resetDate != nil else { return nil }

        return QuotaWindow(
            label: "Credits",
            windowKind: .sliding,
            used: clampedPercent(percent),
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Resets \(formatResetText($0))" } ?? "Legacy Grok credit meter"
        )
    }

    static func parseResetDate(
        iso: String?,
        text: String?,
        refreshedAt: String?,
        now: Date = Date()
    ) -> Date? {
        if let iso = firstNonEmpty(iso),
           let date = parseISODate(iso) {
            return date
        }

        guard let text = firstNonEmpty(text) else { return nil }
        let reference: Date
        if let refreshedAt, let parsedRefreshedAt = parseISODate(refreshedAt) {
            reference = parsedRefreshedAt
        } else {
            reference = now
        }
        return parsePacificResetText(text, reference: reference)
    }

    static func parsePercent(_ value: String?) -> Double? {
        guard var value = firstNonEmpty(value) else { return nil }
        value = value.replacingOccurrences(of: ",", with: "")
        guard let match = value.range(
            of: #"[<>]?\s*([0-9]+(?:\.[0-9]+)?)\s*%"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let raw = String(value[match])
            .replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(raw)
    }

    private static func parseISODate(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private static func parsePacificResetText(_ value: String, reference: Date) -> Date? {
        let cleaned = formatResetText(value)
            .replacingOccurrences(
                of: #"(?i)^(next\s+reset|resets?)\s*:?\s*"#,
                with: "",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let regex = try? NSRegularExpression(
            pattern: #"^([A-Za-z]+)\s+(\d{1,2}),?\s+(\d{1,2}):(\d{2})\s*(PT|PST|PDT)$"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let nsRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard let match = regex.firstMatch(in: cleaned, range: nsRange),
              match.numberOfRanges == 6,
              let monthRange = Range(match.range(at: 1), in: cleaned),
              let dayRange = Range(match.range(at: 2), in: cleaned),
              let hourRange = Range(match.range(at: 3), in: cleaned),
              let minuteRange = Range(match.range(at: 4), in: cleaned),
              let month = monthNumber(String(cleaned[monthRange])),
              let day = Int(cleaned[dayRange]),
              let hour = Int(cleaned[hourRange]),
              let minute = Int(cleaned[minuteRange]) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        let referenceYear = calendar.component(.year, from: reference)

        func makeDate(year: Int) -> Date? {
            var components = DateComponents()
            components.calendar = calendar
            components.timeZone = calendar.timeZone
            components.year = year
            components.month = month
            components.day = day
            components.hour = hour
            components.minute = minute
            return calendar.date(from: components)
        }

        guard var date = makeDate(year: referenceYear) else { return nil }
        if date <= reference.addingTimeInterval(-60 * 60),
           let nextYear = makeDate(year: referenceYear + 1) {
            date = nextYear
        }
        return date
    }

    private static func monthNumber(_ value: String) -> Int? {
        let key = value.prefix(3).lowercased()
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: String(key)) else { return nil }
        return index + 1
    }

    private static func formatResetText(_ value: String) -> String {
        value
            .replacingOccurrences(
                of: #"([A-Za-z])(\d)"#,
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"(\d)([A-Za-z]{2,})"#,
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #",(?=\S)"#,
                with: ", ",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for value in values {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                continue
            }
            return trimmed
        }
        return nil
    }

    private static func firstFinite(_ values: Double?...) -> Double? {
        for value in values {
            guard let value, value.isFinite else { continue }
            return value
        }
        return nil
    }

    private static func clampedPercent(_ value: Double) -> Double {
        min(max(value, 0), 100)
    }
}

nonisolated enum GrokCLIUsageParser {
    private struct RegexMatch {
        let values: [String?]

        subscript(_ index: Int) -> String? {
            guard values.indices.contains(index) else { return nil }
            return values[index]
        }
    }

    static func parse(_ rawText: String, refreshedAt: Date = Date()) -> GrokUsageSnapshot {
        let text = stripANSI(rawText)
        let refreshedAtText = isoString(refreshedAt)

        if let weeklySnapshot = parseWeeklySnapshot(text, refreshedAt: refreshedAt, refreshedAtText: refreshedAtText) {
            return weeklySnapshot
        }

        if let legacySnapshot = parseLegacyCreditSnapshot(text, refreshedAt: refreshedAt, refreshedAtText: refreshedAtText) {
            return legacySnapshot
        }

        return GrokUsageSnapshot(
            usageKind: nil,
            refreshedAt: refreshedAtText,
            confidence: "unavailable"
        )
    }

    static func stripANSI(_ input: String) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0

        while index < scalars.count {
            let scalar = scalars[index]

            if scalar.value == 0x1B {
                index += 1
                guard index < scalars.count else { break }

                let marker = scalars[index].value
                switch marker {
                case 0x5B: // CSI
                    index += 1
                    while index < scalars.count {
                        let value = scalars[index].value
                        index += 1
                        if value >= 0x40 && value <= 0x7E {
                            break
                        }
                    }
                case 0x5D: // OSC
                    index += 1
                    while index < scalars.count {
                        if scalars[index].value == 0x07 {
                            index += 1
                            break
                        }
                        if scalars[index].value == 0x1B,
                           index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                case 0x50: // DCS
                    index += 1
                    while index < scalars.count {
                        if scalars[index].value == 0x1B,
                           index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                default:
                    index += 1
                }
                continue
            }

            switch scalar.value {
            case 0x0D:
                output.append(UnicodeScalar(0x0A)!)
            case 0x08:
                if !output.isEmpty {
                    output.removeLast()
                }
            case 0x00...0x07, 0x0B...0x1F, 0x7F:
                break
            default:
                output.append(scalar)
            }
            index += 1
        }

        return String(output)
    }

    private static func parseWeeklySnapshot(
        _ text: String,
        refreshedAt: Date,
        refreshedAtText: String
    ) -> GrokUsageSnapshot? {
        let usedMatch = firstMatch(
            #"Weekly\s*limit\s*:\s*(<\s*)?([0-9]+(?:\.[0-9]+)?)\s*%"#,
            in: text
        )
        let leftMatch = firstMatch(
            #"Weekly\s*limit\s*left\s*:\s*(<\s*)?([0-9]+(?:\.[0-9]+)?)\s*%"#,
            in: text
        )

        guard usedMatch != nil || leftMatch != nil else {
            return nil
        }

        let directUsed = usedMatch.flatMap { percentValue(lessThanPrefix: $0[1], rawValue: $0[2]) }
        let left = leftMatch.flatMap { percentValue(lessThanPrefix: $0[1], rawValue: $0[2]) }
        let used = directUsed ?? left.map { 100 - $0 }
        let resetText = resetText(from: text)
        let resetAt = resetText.flatMap {
            GrokUsageWindowMapper.parseResetDate(
                iso: nil,
                text: $0,
                refreshedAt: refreshedAtText,
                now: refreshedAt
            )
        }

        return GrokUsageSnapshot(
            usageKind: "weekly_limit",
            weeklyLimitUsedPercent: used.map(clampedPercent),
            weeklyLimitUsedDisplay: usedMatch.map { percentDisplay(lessThanPrefix: $0[1], rawValue: $0[2]) }
                ?? used.map(usedDisplayFromInvertedLeft),
            weeklyLimitLeftPercent: left.map(clampedPercent),
            weeklyLimitLeftDisplay: leftMatch.map { percentDisplay(lessThanPrefix: $0[1], rawValue: $0[2]) },
            prepaidBalanceUSD: prepaidBalanceUSD(in: text),
            resetAtText: resetText,
            weeklyResetAtText: resetText,
            nextResetText: resetText,
            resetAt: resetAt.map(isoString),
            weeklyResetAt: resetAt.map(isoString),
            nextResetAt: resetAt.map(isoString),
            limitWindowSeconds: 7 * 24 * 60 * 60,
            refreshedAt: refreshedAtText,
            confidence: "observed"
        )
    }

    private static func parseLegacyCreditSnapshot(
        _ text: String,
        refreshedAt: Date,
        refreshedAtText: String
    ) -> GrokUsageSnapshot? {
        let creditsMatch = firstMatch(
            #"Credits\s*used\s*:\s*(<\s*)?([0-9]+(?:\.[0-9]+)?)\s*%"#,
            in: text
        )
        let fallbackUsedMatch = creditsMatch == nil
            ? firstMatch(#"\b([0-9]+(?:\.[0-9]+)?)\s*%\s+used\b"#, in: text)
            : nil

        let creditsUsed = creditsMatch.flatMap { percentValue(lessThanPrefix: $0[1], rawValue: $0[2]) }
            ?? fallbackUsedMatch.flatMap { percentValue(lessThanPrefix: nil, rawValue: $0[1]) }

        guard let creditsUsed else {
            return nil
        }

        let resetText = resetText(from: text)
        let resetAt = resetText.flatMap {
            GrokUsageWindowMapper.parseResetDate(
                iso: nil,
                text: $0,
                refreshedAt: refreshedAtText,
                now: refreshedAt
            )
        }

        return GrokUsageSnapshot(
            usageKind: "subscription_credits",
            creditsUsedPercent: clampedPercent(creditsUsed),
            creditsUsedDisplay: creditsMatch.map { percentDisplay(lessThanPrefix: $0[1], rawValue: $0[2]) }
                ?? "\(compactPercent(creditsUsed))%",
            prepaidBalanceUSD: prepaidBalanceUSD(in: text),
            resetAtText: resetText,
            resetAt: resetAt.map(isoString),
            limitWindowSeconds: 30 * 24 * 60 * 60,
            refreshedAt: refreshedAtText,
            confidence: "observed"
        )
    }

    /// The official CLI prints purchased USD credits separately from the quota percentage.
    /// Cursor-painted output can join labels after ANSI removal, so no line boundary is required.
    private static func prepaidBalanceUSD(in text: String) -> Double? {
        guard let raw = firstMatch(#"Credits\s*:\s*\$([0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?)(?![0-9.,])"#, in: text)?[1],
              let amount = Double(raw.replacingOccurrences(of: ",", with: "")),
              amount.isFinite else { return nil }
        return amount
    }

    private static func resetText(from text: String) -> String? {
        guard let match = firstMatch(
            #"\b(?:Next\s*reset|Resets?)\s*:?\s*([A-Za-z]+)\s*(\d{1,2}),?\s*(\d{1,2}):(\d{2})\s*(PT|PST|PDT)"#,
            in: text
        ) else {
            return nil
        }

        guard let month = match[1],
              let day = match[2],
              let hour = match[3],
              let minute = match[4],
              let timeZone = match[5] else {
            return nil
        }
        return "\(month) \(day), \(hour):\(minute) \(timeZone)"
    }

    private static func firstMatch(_ pattern: String, in text: String) -> RegexMatch? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }

        var values: [String?] = []
        values.reserveCapacity(match.numberOfRanges)
        for index in 0..<match.numberOfRanges {
            let range = match.range(at: index)
            guard range.location != NSNotFound,
                  let swiftRange = Range(range, in: text) else {
                values.append(nil)
                continue
            }
            values.append(String(text[swiftRange]))
        }
        return RegexMatch(values: values)
    }

    private static func percentValue(lessThanPrefix: String?, rawValue: String?) -> Double? {
        guard let rawValue, let value = Double(rawValue) else { return nil }
        if lessThanPrefix?.contains("<") == true {
            return min(value, 0.5)
        }
        return value
    }

    private static func percentDisplay(lessThanPrefix: String?, rawValue: String?) -> String {
        let prefix = lessThanPrefix?.contains("<") == true ? "<" : ""
        return "\(prefix)\(rawValue ?? "0")%"
    }

    private static func usedDisplayFromInvertedLeft(_ value: Double) -> String {
        if value >= 99.5 {
            return ">99%"
        }
        return "\(compactPercent(value))%"
    }

    private static func compactPercent(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.005 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", value)
    }

    private static func clampedPercent(_ value: Double) -> Double {
        min(max(value, 0), 100)
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

enum GrokCLIUsageProbe {
    static func fetchSnapshot(credentials: ProviderCredential?) async -> GrokUsageSnapshot? {
        #if os(macOS)
        guard let access = GrokCLIUsageAccess.resolve(credentials: credentials) else {
            return nil
        }
        defer { access.stop() }
        let cliSnapshot = runGrokUsageProbe(binaryURL: access.binaryURL, grokHomeURL: access.rootURL)
        let billingSnapshot = GrokLocalBillingLogReader.latestSnapshot(rootURL: access.rootURL)
        if var billingSnapshot,
           GrokUsageWindowMapper.quotaWindow(from: billingSnapshot) != nil {
            // Older log schemas can omit a balance that the same CLI probe displayed.
            billingSnapshot.prepaidBalanceUSD = billingSnapshot.prepaidBalanceUSD ?? cliSnapshot?.prepaidBalanceUSD
            return billingSnapshot
        }
        return cliSnapshot
        #else
        return nil
        #endif
    }
}
