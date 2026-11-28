import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralVibeUsageReader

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

