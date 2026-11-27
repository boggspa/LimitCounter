import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Support
enum SpendProviderCredentialField {
    static let manualSpent = "manualSpent"
    static let manualAllowance = "manualAllowance"
    static let mistralApiSpent = "mistralApiSpent"
    static let mistralApiAllowance = "mistralApiAllowance"
    static let manualCurrency = "manualCurrency"
    static let manualResetAt = "manualResetAt"
    static let manualCurrentBalance = "manualCurrentBalance"
    static let manualTopUpTotal = "manualTopUpTotal"
    static let manualPlanName = "manualPlanName"
    static let manualWeeklyUsedPercent = "manualWeeklyUsedPercent"
    static let anchorUpdatedAt = "anchorUpdatedAt"
    static let metaCookieHeader = "metaCookieHeader"
    static let museCliBookmark = "museCliBookmark"
    static let museCachedCurrentPercent = "museCachedCurrentPercent"
    static let museCachedCurrentResetAt = "museCachedCurrentResetAt"
    static let museCachedWeeklyPercent = "museCachedWeeklyPercent"
    static let museCachedWeeklyResetAt = "museCachedWeeklyResetAt"
    static let museCachedPlanName = "museCachedPlanName"
    static let museCachedAt = "museCachedAt"
    static let cerebrasCookieHeader = "cerebrasCookieHeader"
    static let cerebrasCachedBalance = "cerebrasCachedBalance"
    static let cerebrasCachedSpend = "cerebrasCachedSpend"
    static let cerebrasCachedCurrency = "cerebrasCachedCurrency"
    static let cerebrasCachedResetAt = "cerebrasCachedResetAt"
    static let browserSessionID = "browserSessionID"
    static let browserSessionURL = "browserSessionURL"
    static let cerebrasCachedAt = "cerebrasCachedAt"
    static let qwenCookieHeader = "qwenCookieHeader"
    static let mimoCookieHeader = "mimoCookieHeader"
    static let tokenPlanCachedUsedPercent = "tokenPlanCachedUsedPercent"
    static let tokenPlanCachedPlanName = "tokenPlanCachedPlanName"
    static let tokenPlanCachedResetAt = "tokenPlanCachedResetAt"
    static let tokenPlanCachedAt = "tokenPlanCachedAt"
    /// The period the meter reported at import time, so a cached reading keeps
    /// its label and its reset window instead of reverting to the default.
    static let tokenPlanCachedMeterPeriod = "tokenPlanCachedMeterPeriod"
}

enum ProviderDateParser {
    static func parse(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }

        for format in ["yyyy-MM-dd", "MM/dd/yyyy", "dd/MM/yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

struct SecurityScopedCredentialAccess {
    let url: URL
    let stop: () -> Void

    static func resolve(
        credentials: ProviderCredential?,
        fallbackURL: URL? = nil
    ) -> SecurityScopedCredentialAccess? {
        if let bookmarkData = credentials?.bookmarkData
            ?? credentials?.extraFields?["bookmarkData"].flatMap({ Data(base64Encoded: $0) }) {
            var stale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = .withSecurityScope
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                bookmarkDataIsStale: &stale
            ) {
                if stale { print("[SpendProvider] Security-scoped bookmark is stale") }
                let didStart = url.startAccessingSecurityScopedResource()
                return SecurityScopedCredentialAccess(url: url) {
                    if didStart { url.stopAccessingSecurityScopedResource() }
                }
            }
        }

        if let path = credentials?.normalizedCustomEndpoint {
            let url = URL(fileURLWithPath: path)
            let didStart = url.startAccessingSecurityScopedResource()
            return SecurityScopedCredentialAccess(url: url) {
                if didStart { url.stopAccessingSecurityScopedResource() }
            }
        }

        guard let fallbackURL else { return nil }
        return SecurityScopedCredentialAccess(url: fallbackURL, stop: {})
    }
}

struct MistralLocalUsageSummary {
    struct CostObservation {
        let timestamp: Date
        let costUSD: Double
    }

    let currentMonthCostUSD: Double
    let last30DaysCostUSD: Double
    let inputTokens: Double
    let outputTokens: Double
    let events: [UsageEvent]
    let analyticsBuckets: [UsageAnalyticsBucket]
    let costObservations: [CostObservation]

    func costUSD(since date: Date) -> Double {
        costObservations
            .filter { $0.timestamp > date }
            .reduce(0) { $0 + $1.costUSD }
    }
}

/// TaskWraith / AGBench Mistral catalogue rates (Vibe CLI DEFAULT_MODELS).
struct MistralModelRate: Equatable {
    let inputUsdPerMillion: Double
    let outputUsdPerMillion: Double

    static let medium = MistralModelRate(inputUsdPerMillion: 1.5, outputUsdPerMillion: 7.5)
    static let devstralSmall = MistralModelRate(inputUsdPerMillion: 0.1, outputUsdPerMillion: 0.3)

    /// Pricing lookup: aliases first, then exact seat ids, else fail-safe **medium**.
    static func lookup(_ model: String?) -> MistralModelRate {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return .medium }
        switch trimmed {
        case "devstral-small", "devstral-small-latest":
            return .devstralSmall
        case "mistral-medium-3.5", "mistral-vibe-cli-latest":
            return .medium
        default:
            return .medium
        }
    }

    func estimateUSD(inputTokens: Int, outputTokens: Int) -> Double {
        Double(max(inputTokens, 0)) / 1_000_000 * inputUsdPerMillion
            + Double(max(outputTokens, 0)) / 1_000_000 * outputUsdPerMillion
    }
}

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

/// Offline TaskWraith doctrine: unique message payload chars÷4 × catalogue rates.
///
/// Live TaskWraith cannot see ACP usage, so it projects `ceil(chars/4)` over the
/// host prompt + assistant/tool stream (not Vibe system/tools config). After the
/// fact, replaying every growing API context turn overcounts (~7× vs TW). Counting
/// each unique `messages.jsonl` payload char once empirically tracks TW's cycle
/// local spend. `session_cost` is ignored — it bills cumulative API prompt tokens
/// at full input price (including cache).
enum MistralSessionCostEstimator {
    struct Estimate {
        let inputTokens: Double
        let outputTokens: Double
        let costUSD: Double
        let source: UsageAnalyticsSource
        let note: String
    }

    private static let jsonlMaximumBytes = 2 * 1_048_576
    static let messagesParseCacheProvider = "mistralVibeMessages"

    /// A `messages.jsonl`'s counts, a pure function of its bytes. `counted`
    /// is false when no line parsed, which sends the estimate to its
    /// fallback just as an unreadable file does.
    private struct CachedCharCounts: Codable {
        let counted: Bool
        let input: Int
        let output: Int

        enum CodingKeys: String, CodingKey {
            case counted = "c"
            case input = "i"
            case output = "o"
        }
    }

    static func estimate(
        activeModel: String?,
        sessionPromptTokens: Double?,
        sessionCompletionTokens: Double?,
        sessionDirectory: URL,
        parseCache: TelemetryParseCache? = nil
    ) -> Estimate {
        let rate = MistralModelRate.lookup(activeModel)
        let jsonlURL = sessionDirectory.appendingPathComponent("messages.jsonl", isDirectory: false)
        if let chars = messageCharCounts(jsonlURL: jsonlURL, parseCache: parseCache) {
            let inputTokens = MistralTokenEstimate.estimateTokensFromChars(chars.input)
            let outputTokens = MistralTokenEstimate.estimateTokensFromChars(chars.output)
            return Estimate(
                inputTokens: Double(inputTokens),
                outputTokens: Double(outputTokens),
                costUSD: rate.estimateUSD(inputTokens: inputTokens, outputTokens: outputTokens),
                source: .localEstimate,
                note: "TaskWraith-style chars÷4 × catalogue"
            )
        }

        // Fallback when messages.jsonl is missing/too large: reprice vendor tokens
        // with the catalogue (never trust opaque session_cost / meta $/M).
        let input = Int(max(sessionPromptTokens ?? 0, 0))
        let output = Int(max(sessionCompletionTokens ?? 0, 0))
        return Estimate(
            inputTokens: Double(input),
            outputTokens: Double(output),
            costUSD: rate.estimateUSD(inputTokens: input, outputTokens: output),
            source: .localEstimate,
            note: "Catalogue × Vibe session tokens"
        )
    }

    /// `uniqueMessageCharCounts`, parsed only when the file has changed since
    /// the last scan. A session's messages stop changing once it ends, and
    /// re-counting a thousand of them was most of a Mistral refresh.
    private static func messageCharCounts(
        jsonlURL: URL,
        parseCache: TelemetryParseCache?
    ) -> (input: Int, output: Int)? {
        let values = try? jsonlURL.resourceValues(
            forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        )
        guard values?.isRegularFile == true,
              let fileSize = values?.fileSize,
              fileSize >= 0,
              fileSize <= jsonlMaximumBytes else { return nil }
        guard let parseCache, let modifiedAt = values?.contentModificationDate else {
            return uniqueMessageCharCounts(jsonlURL: jsonlURL) ?? nil
        }

        if let cached = parseCache.value(
            CachedCharCounts.self,
            provider: messagesParseCacheProvider,
            path: jsonlURL.path,
            modifiedAt: modifiedAt,
            size: fileSize
        ) {
            return cached.counted ? (cached.input, cached.output) : nil
        }
        // An unreadable file is retried next scan rather than cached.
        guard let counts = uniqueMessageCharCounts(jsonlURL: jsonlURL) else { return nil }
        parseCache.store(
            CachedCharCounts(
                counted: counts != nil,
                input: counts?.input ?? 0,
                output: counts?.output ?? 0
            ),
            provider: messagesParseCacheProvider,
            path: jsonlURL.path,
            modifiedAt: modifiedAt,
            size: fileSize
        )
        return counts
    }

    /// UTF-16 code unit counts (JS `.length` / TaskWraith doctrine). Content is never retained.
    /// System prompt / tools_available are excluded — live TW meters host prompt + stream only.
    ///
    /// Nil when the file cannot be read; `.some(nil)` when no line held a
    /// message. The caller has already bounded the file to `jsonlMaximumBytes`.
    private static func uniqueMessageCharCounts(
        jsonlURL: URL
    ) -> (input: Int, output: Int)?? {
        guard let data = try? Data(contentsOf: jsonlURL) else { return nil }

        var inputChars = 0
        var outputChars = 0
        var parsedAnyLine = false
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[lineStart..<lineEnd]
            lineStart = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let role = (object["role"] as? String)?.lowercased() else { continue }
            parsedAnyLine = true
            accumulate(role: role, object: object, inputChars: &inputChars, outputChars: &outputChars)
        }

        guard parsedAnyLine || inputChars > 0 || outputChars > 0 else { return .some(nil) }
        return (inputChars, outputChars)
    }

    private static func accumulate(
        role: String,
        object: [String: Any],
        inputChars: inout Int,
        outputChars: inout Int
    ) {
        switch role {
        case "assistant":
            outputChars += utf16Count(object["content"])
            outputChars += utf16Count(object["reasoning_content"])
            outputChars += toolCallChars(object["tool_calls"])
        case "tool":
            inputChars += toolResultChars(object)
        default:
            // user / system / unknown → input lane
            inputChars += utf16Count(object["content"])
        }
    }

    private static func utf16Count(_ value: Any?) -> Int {
        guard let value else { return 0 }
        if let string = value as? String { return string.utf16.count }
        if let number = value as? NSNumber { return "\(number)".utf16.count }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            return text.utf16.count
        }
        return 0
    }

    private static func toolCallChars(_ value: Any?) -> Int {
        guard let calls = value as? [Any] else { return utf16Count(value) }
        var total = 0
        for call in calls {
            guard let object = call as? [String: Any] else {
                total += utf16Count(call)
                continue
            }
            let function = object["function"] as? [String: Any]
            total += utf16Count(function?["name"] ?? object["name"])
            total += utf16Count(function?["arguments"] ?? object["arguments"] ?? object["input"])
        }
        return total
    }

    private static func toolResultChars(_ object: [String: Any]) -> Int {
        let content = utf16Count(object["content"])
        if content > 0 { return content }
        return utf16Count(object["tool_result"] ?? object["output"])
    }
}

enum MistralVibeUsageReader {
    private struct SessionMeta: Decodable {
        struct Stats: Decodable {
            let sessionPromptTokens: Double?
            let sessionCompletionTokens: Double?
            let sessionCost: Double?
            let inputPricePerMillion: Double?
            let outputPricePerMillion: Double?

            enum CodingKeys: String, CodingKey {
                case sessionPromptTokens = "session_prompt_tokens"
                case sessionCompletionTokens = "session_completion_tokens"
                case sessionCost = "session_cost"
                case inputPricePerMillion = "input_price_per_million"
                case outputPricePerMillion = "output_price_per_million"
            }
        }

        struct Configuration: Decodable {
            let activeModel: String?

            enum CodingKeys: String, CodingKey {
                case activeModel = "active_model"
            }
        }

        let startTime: String?
        let endTime: String?
        let stats: Stats?
        let config: Configuration?

        enum CodingKeys: String, CodingKey {
            case startTime = "start_time"
            case endTime = "end_time"
            case stats
            case config
        }
    }

    private struct DailyKey: Hashable {
        let start: Date
        let model: String
    }

    private struct DailyValue {
        var inputTokens = 0.0
        var outputTokens = 0.0
        var costUSD = 0.0
        var requests = 0.0
        var note = "TaskWraith-style chars÷4 × catalogue"
    }

    /// What a scan uses from one `meta.json`. The files run to a few hundred
    /// KB each, so decoding a thousand of them on every refresh cost more
    /// than the rest of the scan; this is cached until the file changes.
    private struct CachedSessionMeta: Codable {
        /// False when the file did not decode or carried no stats, which
        /// skips the session.
        let usable: Bool
        let timestamp: Date?
        let activeModel: String?
        let sessionPromptTokens: Double?
        let sessionCompletionTokens: Double?

        enum CodingKeys: String, CodingKey {
            case usable = "u"
            case timestamp = "t"
            case activeModel = "m"
            case sessionPromptTokens = "p"
            case sessionCompletionTokens = "c"
        }

        init(data: Data) {
            guard let meta = try? JSONDecoder().decode(SessionMeta.self, from: data),
                  let stats = meta.stats else {
                self.init(
                    usable: false,
                    timestamp: nil,
                    activeModel: nil,
                    sessionPromptTokens: nil,
                    sessionCompletionTokens: nil
                )
                return
            }
            self.init(
                usable: true,
                timestamp: ProviderDateParser.parse(meta.endTime) ?? ProviderDateParser.parse(meta.startTime),
                activeModel: meta.config?.activeModel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                sessionPromptTokens: stats.sessionPromptTokens,
                sessionCompletionTokens: stats.sessionCompletionTokens
            )
        }

        init(
            usable: Bool,
            timestamp: Date?,
            activeModel: String?,
            sessionPromptTokens: Double?,
            sessionCompletionTokens: Double?
        ) {
            self.usable = usable
            self.timestamp = timestamp
            self.activeModel = activeModel
            self.sessionPromptTokens = sessionPromptTokens
            self.sessionCompletionTokens = sessionCompletionTokens
        }
    }

    private static let parseCacheProvider = "mistralVibeMeta"

    /// Bump when local cost doctrine changes so watermarked manual anchors rebase.
    static let estimateDoctrineVersion = "tw-est-v1"

    static func read(
        rootURL: URL,
        now: Date = Date(),
        parseCache: TelemetryParseCache = .shared
    ) -> MistralLocalUsageSummary? {
        let sessionsURL = normalizedSessionsURL(rootURL)
        guard FileManager.default.fileExists(atPath: sessionsURL.path) else { return nil }

        let cutoff = now.addingTimeInterval(-40 * 86_400)
        let utcCalendar = Self.utcCalendar
        var daily: [DailyKey: DailyValue] = [:]
        var events: [UsageEvent] = []
        var costObservations: [MistralLocalUsageSummary.CostObservation] = []
        var scannedMetaFiles = 0
        var candidates: [(url: URL, modified: Date?, size: Int)] = []

        guard let enumerator = FileManager.default.enumerator(
            at: sessionsURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }

        for case let fileURL as URL in enumerator {
            guard fileURL.lastPathComponent == "meta.json" else { continue }
            scannedMetaFiles += 1
            if scannedMetaFiles > 20_000 { break }

            let values = try? fileURL.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            )
            guard values?.isRegularFile == true else { continue }
            if let modified = values?.contentModificationDate, modified < cutoff { continue }
            guard (values?.fileSize ?? Int.max) <= 1_048_576 else { continue }
            candidates.append((fileURL, values?.contentModificationDate, values?.fileSize ?? 0))
        }

        candidates.sort { lhs, rhs in
            (lhs.modified ?? .distantPast) > (rhs.modified ?? .distantPast)
        }

        // Both files of a finished session stop changing, so a steady-state
        // refresh reads neither; only the session being written is parsed.
        parseCache.prune(provider: parseCacheProvider, keepingNewest: max(candidates.count * 2, 512))
        parseCache.prune(
            provider: MistralSessionCostEstimator.messagesParseCacheProvider,
            keepingNewest: max(candidates.count * 2, 512)
        )
        defer { parseCache.persist() }

        for candidate in candidates.prefix(2_000) {
            guard let meta = sessionMeta(for: candidate, parseCache: parseCache),
                  meta.usable else { continue }

            let timestamp = meta.timestamp
                ?? candidate.modified
                ?? now
            guard timestamp >= cutoff else { continue }

            let activeModel = meta.activeModel
            let estimate = MistralSessionCostEstimator.estimate(
                activeModel: activeModel,
                sessionPromptTokens: meta.sessionPromptTokens,
                sessionCompletionTokens: meta.sessionCompletionTokens,
                sessionDirectory: candidate.url.deletingLastPathComponent(),
                parseCache: parseCache
            )
            let input = estimate.inputTokens
            let output = estimate.outputTokens
            let cost = max(estimate.costUSD, 0)
            let model = activeModel ?? "Mistral Vibe"
            let day = utcCalendar.startOfDay(for: timestamp)
            let key = DailyKey(start: day, model: model)
            var value = daily[key] ?? DailyValue()
            value.inputTokens += input
            value.outputTokens += output
            value.costUSD += cost
            value.requests += 1
            value.note = estimate.note
            daily[key] = value
            costObservations.append(.init(timestamp: timestamp, costUSD: cost))
            events.append(
                UsageEvent(
                    timestamp: timestamp,
                    tokens: input + output > 0 ? input + output : nil,
                    model: model,
                    type: .telemetry
                )
            )
        }

        guard !daily.isEmpty else { return nil }
        let monthStart = utcCalendar.date(
            from: utcCalendar.dateComponents([.year, .month], from: now)
        ) ?? utcCalendar.startOfDay(for: now)
        let thirtyDayCutoff = now.addingTimeInterval(-30 * 86_400)
        let analytics = daily.map { key, value in
            UsageAnalyticsBucket(
                startDate: key.start,
                endDate: utcCalendar.date(byAdding: .day, value: 1, to: key.start)
                    ?? key.start.addingTimeInterval(86_400),
                model: key.model,
                inputTokens: value.inputTokens,
                outputTokens: value.outputTokens,
                requests: value.requests,
                costUSD: value.costUSD,
                source: .localEstimate,
                note: value.note
            )
        }.sorted { $0.startDate > $1.startDate }

        return MistralLocalUsageSummary(
            currentMonthCostUSD: analytics.filter { $0.startDate >= monthStart }.compactMap(\.costUSD).reduce(0, +),
            last30DaysCostUSD: analytics.filter { $0.endDate >= thirtyDayCutoff }.compactMap(\.costUSD).reduce(0, +),
            inputTokens: analytics.reduce(0) { $0 + $1.inputTokens },
            outputTokens: analytics.reduce(0) { $0 + $1.outputTokens },
            events: events.sorted { $0.timestamp > $1.timestamp },
            analyticsBuckets: analytics,
            costObservations: costObservations
        )
    }

    /// Nil when the file cannot be read, which is retried next scan rather
    /// than cached.
    private static func sessionMeta(
        for candidate: (url: URL, modified: Date?, size: Int),
        parseCache: TelemetryParseCache
    ) -> CachedSessionMeta? {
        if let modified = candidate.modified,
           let cached = parseCache.value(
            CachedSessionMeta.self,
            provider: parseCacheProvider,
            path: candidate.url.path,
            modifiedAt: modified,
            size: candidate.size
           ) {
            return cached
        }
        guard let data = boundedFileData(at: candidate.url, maximumBytes: 1_048_576) else { return nil }
        let meta = CachedSessionMeta(data: data)
        if let modified = candidate.modified {
            parseCache.store(
                meta,
                provider: parseCacheProvider,
                path: candidate.url.path,
                modifiedAt: modified,
                size: candidate.size
            )
        }
        return meta
    }

    private static func normalizedSessionsURL(_ selectedURL: URL) -> URL {
        if selectedURL.lastPathComponent == "meta.json" {
            return selectedURL.deletingLastPathComponent().deletingLastPathComponent()
        }
        if selectedURL.lastPathComponent == "session" { return selectedURL }
        if selectedURL.lastPathComponent == "logs" {
            return selectedURL.appendingPathComponent("session", isDirectory: true)
        }
        return selectedURL.appendingPathComponent("logs/session", isDirectory: true)
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct MistralAdminUsageResult {
    let totalSpend: Double
    let totalSpendIsComplete: Bool
    let vibeSpend: Double?
    let currency: String
    let periodStart: Date?
    let periodEnd: Date?
}

enum MistralAdminUsageParser {
    private static let categories = [
        "chat", "completion", "ocr", "audio", "audio_characters", "connectors",
        "libraries_api", "fine_tuning", "vibe_usage"
    ]
    private static let costFields = ["cost", "amount", "total_cost", "totalCost", "spend", "total", "cost_amount"]

    static func parse(data: Data) -> MistralAdminUsageResult? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var envelopes = [root]
        for key in ["usage", "data", "categories", "breakdown"] {
            if let nested = root[key] as? [String: Any] { envelopes.append(nested) }
        }

        var categoryCosts: [String: Double] = [:]
        var hasUnparsedCategory = false
        for category in categories {
            var categoryWasPresent = false
            for envelope in envelopes where categoryCosts[category] == nil {
                guard envelope.keys.contains(category) else { continue }
                categoryWasPresent = true
                if let cost = readCost(envelope[category]) { categoryCosts[category] = cost }
            }
            if categoryWasPresent, categoryCosts[category] == nil { hasUnparsedCategory = true }
        }

        let declared = readCost(root["total"])
            ?? readCost(root["total_cost"])
            ?? readCost(root["totalCost"])
        guard declared != nil || !categoryCosts.isEmpty else { return nil }
        let total = declared ?? categoryCosts.values.reduce(0, +)
        let currency = currencyCode(from: root)
        return MistralAdminUsageResult(
            totalSpend: total,
            totalSpendIsComplete: declared != nil || !hasUnparsedCategory,
            vibeSpend: categoryCosts["vibe_usage"],
            currency: currency,
            periodStart: ProviderDateParser.parse(root["start_date"] as? String),
            periodEnd: ProviderDateParser.parse(root["end_date"] as? String)
        )
    }

    private static func readCost(_ value: Any?) -> Double? {
        if let value = value as? NSNumber, value.doubleValue >= 0 { return value.doubleValue }
        if let value = value as? String, let number = Double(value), number >= 0 { return number }
        guard let object = value as? [String: Any] else { return nil }
        for field in costFields {
            if let result = readCost(object[field]) { return result }
        }
        return nil
    }

    private static func currencyCode(from root: [String: Any]) -> String {
        if let value = (root["currency"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            return value.uppercased()
        }
        switch (root["currency_symbol"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
        case "$": return "USD"
        case "£": return "GBP"
        case "€": return "EUR"
        default: return "billing units"
        }
    }
}

struct MistralAdminUsageClient {
    func fetch(apiKey: String, now: Date = Date()) async -> MistralAdminUsageResult? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let month = calendar.component(.month, from: now)
        let year = calendar.component(.year, from: now)
        guard var components = URLComponents(string: "https://api.mistral.ai/v1/admin/usage") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "month", value: String(month)),
            URLQueryItem(name: "year", value: String(year))
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  data.count <= 1_048_576 else {
                return nil
            }
            return MistralAdminUsageParser.parse(data: data)
        } catch {
            return nil
        }
    }
}

/// Resolves the subscription pool that Vibe Code actually consumes.
///
/// Mistral's subscription page now exposes the shared "Included monthly usage"
/// pool and a separate Vibe Code budget. Older Limit Counter credentials stored
/// the shared Pro allowance (EUR 25.50) as the Mistral meter's ceiling. Keep the
/// migration narrow: only the known legacy Pro/Team figure is rewritten, while
/// any other user-entered allowance remains authoritative.
enum MistralVibeBudgetResolver {
    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    private static let legacySharedPoolUSD = 27.8
    private static let legacySharedPoolEUR = 25.5
    private static let legacyTolerance = 0.05

    static func effectiveAllowance(
        rawAllowance: Double?,
        currency: String,
        planName: String?,
        configuredBudgetUSD: Double?
    ) -> Double? {
        if isLegacySharedPoolAllowance(rawAllowance, currency: currency, planName: planName) {
            return defaultAllowance(currency: currency, planName: planName, configuredBudgetUSD: configuredBudgetUSD)
        }
        if let rawAllowance, rawAllowance > 0 { return rawAllowance }
        return defaultAllowance(currency: currency, planName: planName, configuredBudgetUSD: configuredBudgetUSD)
    }

    static func defaultApiAllowance(
        rawAllowance: Double?,
        currency: String,
        planName: String?
    ) -> Double? {
        if let rawAllowance, rawAllowance > 0 { return rawAllowance }
        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isProOrTeam = normalizedPlan.contains("pro") || normalizedPlan.contains("team")
        let isFree = normalizedPlan.contains("free")
        let usdBudget = isProOrTeam ? 27.8 : (isFree || normalizedPlan.isEmpty ? 0.0 : 5.0)

        switch currency.uppercased() {
        case "EUR":
            return isProOrTeam ? 25.5 : (isFree || normalizedPlan.isEmpty ? 0.0 : 5.0 * 0.92)
        case "USD":
            return usdBudget
        case "GBP":
            return amountInCurrency(usdBudget, currency: "GBP")
        default:
            return amountInCurrency(usdBudget, currency: currency)
        }
    }

    /// The old anchor's spend belongs to the shared pool, not the new Vibe bar.
    /// Keep a larger manual value because it is likely a fresh Vibe-console
    /// reading entered after the budget split.
    static func shouldDiscardLegacyAnchor(
        rawAllowance: Double?,
        rawSpent: Double?,
        currency: String,
        planName: String?
    ) -> Bool {
        guard isLegacySharedPoolAllowance(rawAllowance, currency: currency, planName: planName) else {
            return false
        }
        guard let rawSpent else { return true }
        return rawSpent <= legacySharedPoolAllowance(currency: currency) + legacyTolerance
    }

    static func convert(_ amount: Double, from sourceCurrency: String, to targetCurrency: String) -> Double? {
        guard let sourceRate = unitsPerUSD[sourceCurrency.uppercased()],
              let targetRate = unitsPerUSD[targetCurrency.uppercased()] else {
            return nil
        }
        return amount / sourceRate * targetRate
    }

    static func amountInCurrency(_ usd: Double, currency: String) -> Double? {
        guard let rate = unitsPerUSD[currency.uppercased()] else { return nil }
        return usd * rate
    }

    private static func defaultAllowance(
        currency: String,
        planName: String?,
        configuredBudgetUSD: Double?
    ) -> Double? {
        if let configuredBudgetUSD, configuredBudgetUSD > 0,
           let configured = amountInCurrency(configuredBudgetUSD, currency: currency) {
            return configured
        }

        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isProOrTeam = normalizedPlan.contains("pro") || normalizedPlan.contains("team")
        let isFree = normalizedPlan.contains("free")
        let usdBudget = isProOrTeam ? 278.0 : 9.25

        switch currency.uppercased() {
        case "EUR":
            return isProOrTeam ? 255 : (isFree || normalizedPlan.isEmpty ? 8.5 : usdBudget * 0.92)
        case "USD":
            return usdBudget
        case "GBP":
            return amountInCurrency(usdBudget, currency: "GBP")
        default:
            return nil
        }
    }

    private static func isLegacySharedPoolAllowance(
        _ rawAllowance: Double?,
        currency: String,
        planName: String?
    ) -> Bool {
        guard let rawAllowance, rawAllowance > 0 else { return false }
        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard normalizedPlan.contains("pro") || normalizedPlan.contains("team") else { return false }
        let expected = legacySharedPoolAllowance(currency: currency)
        return abs(rawAllowance - expected) <= max(legacyTolerance, expected * 0.01)
    }

    private static func legacySharedPoolAllowance(currency: String) -> Double {
        switch currency.uppercased() {
        case "EUR": return legacySharedPoolEUR
        case "USD": return legacySharedPoolUSD
        default: return legacySharedPoolUSD * (unitsPerUSD[currency.uppercased()] ?? 1)
        }
    }
}

enum MistralAnchorWatermarkStore {
    struct Adjustment {
        let spend: Double
        let localIncrement: Double
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    /// One account's watermark. The primary account keeps the keys it has
    /// always used; a second account's anchor must not advance the first's.
    private struct Keys {
        let signature: String
        let localCost: String
        let localMonth: String
        let accumulatedCost: String
        let hasBaseline: String

        init(account: ProviderAccountKey) {
            let suffix = account.isPrimary ? "" : "#\(account.slot)"
            signature = "mistral.manualAnchor.signature\(suffix)"
            localCost = "mistral.manualAnchor.localCostUSD\(suffix)"
            localMonth = "mistral.manualAnchor.localCostMonth\(suffix)"
            accumulatedCost = "mistral.manualAnchor.accumulatedLocalCostUSD\(suffix)"
            hasBaseline = "mistral.manualAnchor.hasLocalBaseline\(suffix)"
        }

        var all: [String] { [signature, localCost, localMonth, accumulatedCost, hasBaseline] }
    }

    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    static func adjustment(
        anchoredSpend: Double,
        currentLocalSpendUSD: Double?,
        currency: String,
        signature: String,
        initialLocalIncrementUSD: Double = 0,
        now: Date = Date(),
        account: ProviderAccountKey = .primary(.mistral),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Adjustment {
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return Adjustment(spend: anchoredSpend, localIncrement: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        let keys = Keys(account: account)
        guard defaults.string(forKey: keys.signature) == signature else {
            defaults.set(signature, forKey: keys.signature)
            let recoveredIncrement = max(initialLocalIncrementUSD, 0)
            defaults.set(recoveredIncrement, forKey: keys.accumulatedCost)
            if let currentLocalSpendUSD {
                defaults.set(currentLocalSpendUSD, forKey: keys.localCost)
                defaults.set(monthKey(for: now), forKey: keys.localMonth)
                defaults.set(true, forKey: keys.hasBaseline)
            } else {
                defaults.removeObject(forKey: keys.localCost)
                defaults.removeObject(forKey: keys.localMonth)
                defaults.set(false, forKey: keys.hasBaseline)
            }
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: recoveredIncrement,
                conversionRate: conversionRate
            )
        }

        var accumulated = defaults.double(forKey: keys.accumulatedCost)
        guard let currentLocalSpendUSD else {
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }
        let currentMonth = monthKey(for: now)
        guard defaults.bool(forKey: keys.hasBaseline) else {
            if defaults.object(forKey: keys.localCost) != nil {
                let legacyBaseline = defaults.double(forKey: keys.localCost)
                accumulated += max(currentLocalSpendUSD - legacyBaseline, 0)
                defaults.set(accumulated, forKey: keys.accumulatedCost)
            } else if initialLocalIncrementUSD > accumulated {
                accumulated = initialLocalIncrementUSD
                defaults.set(accumulated, forKey: keys.accumulatedCost)
            }
            defaults.set(currentLocalSpendUSD, forKey: keys.localCost)
            defaults.set(currentMonth, forKey: keys.localMonth)
            defaults.set(true, forKey: keys.hasBaseline)
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let previousLocalCost = defaults.double(forKey: keys.localCost)
        let storedLocalCost: Double
        if defaults.string(forKey: keys.localMonth) == currentMonth {
            accumulated += max(currentLocalSpendUSD - previousLocalCost, 0)
            storedLocalCost = max(currentLocalSpendUSD, previousLocalCost)
        } else {
            // The local month-to-date counter restarted. Preserve previously
            // accumulated post-anchor spend and begin with the new month.
            accumulated += currentLocalSpendUSD
            storedLocalCost = currentLocalSpendUSD
        }
        defaults.set(storedLocalCost, forKey: keys.localCost)
        defaults.set(currentMonth, forKey: keys.localMonth)
        defaults.set(accumulated, forKey: keys.accumulatedCost)
        return result(
            anchoredSpend: anchoredSpend,
            accumulatedUSD: accumulated,
            conversionRate: conversionRate
        )
    }

    static func adjustedSpend(
        anchoredSpend: Double,
        currentLocalSpendUSD: Double?,
        currency: String,
        signature: String,
        initialLocalIncrementUSD: Double = 0,
        now: Date = Date(),
        account: ProviderAccountKey = .primary(.mistral),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Double {
        adjustment(
            anchoredSpend: anchoredSpend,
            currentLocalSpendUSD: currentLocalSpendUSD,
            currency: currency,
            signature: signature,
            initialLocalIncrementUSD: initialLocalIncrementUSD,
            now: now,
            account: account,
            defaults: overrideDefaults
        ).spend
    }

    /// Forgets a removed account's watermark.
    static func clear(for account: ProviderAccountKey, defaults overrideDefaults: UserDefaults? = nil) {
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        for key in Keys(account: account).all {
            defaults.removeObject(forKey: key)
        }
    }

    private static func result(
        anchoredSpend: Double,
        accumulatedUSD: Double,
        conversionRate: Double
    ) -> Adjustment {
        let localIncrement = max(accumulatedUSD, 0) * conversionRate
        return Adjustment(
            spend: anchoredSpend + localIncrement,
            localIncrement: localIncrement
        )
    }

    private static func monthKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM"
        return formatter.string(from: date)
    }
}

