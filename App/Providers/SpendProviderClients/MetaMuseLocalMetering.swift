import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Meta / Muse local metering

struct MuseModelRate: Equatable {
    let inputUsdPerMillion: Double
    let outputUsdPerMillion: Double
    let cachedUsdPerMillion: Double
    let currency: String

    static let sparkDefault = MuseModelRate(
        inputUsdPerMillion: 1.25,
        outputUsdPerMillion: 4.25,
        cachedUsdPerMillion: 0.15,
        currency: "USD"
    )

    /// Baked-in rates for muse-spark-1.2 / muse-default / any muse-* id.
    static func defaultRate(for modelId: String?) -> MuseModelRate {
        let id = modelId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if id.isEmpty || id.hasPrefix("muse-") || id == "muse-default" || id == "muse-spark-1.2" {
            return .sparkDefault
        }
        return .sparkDefault
    }
}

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

enum MuseModelCatalogRateLoader {
    static func load(from dataHomeURL: URL, modelId: String) -> MuseModelRate? {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let root = normalizedMuseDataHomeURL(dataHomeURL)
        let catalogDir = root.appendingPathComponent("model-catalog", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: catalogDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }

        for fileURL in entries where fileURL.pathExtension.lowercased() == "json" {
            guard let data = boundedFileData(at: fileURL, maximumBytes: 4 * 1_024 * 1_024),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json["rows"] as? [Any] else { continue }
            for row in rows {
                guard let record = row as? [String: Any] else { continue }
                let mid = stringValue(record["model_id"])
                    ?? stringValue(record["id"])
                    ?? stringValue(record["model"])
                guard mid == id, let rate = parseCost(record["cost"]) else { continue }
                return rate
            }
        }
        return nil
    }

    static func parseCost(_ cost: Any?) -> MuseModelRate? {
        guard let record = cost as? [String: Any] else { return nil }
        guard let input = finiteNumber(record["input"]),
              let output = finiteNumber(record["output"]),
              let cached = finiteNumber(record["cached"]),
              input >= 0, output >= 0, cached >= 0 else { return nil }
        let currency = stringValue(record["currency"])?.uppercased() ?? "USD"
        return MuseModelRate(
            inputUsdPerMillion: input,
            outputUsdPerMillion: output,
            cachedUsdPerMillion: cached,
            currency: currency
        )
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number.isFinite ? number : nil
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            let double = number.doubleValue
            return double.isFinite ? double : nil
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let double = Double(trimmed), double.isFinite else { return nil }
            return double
        default:
            return nil
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct MuseMeterSnapshot: Equatable {
    var museSessionId: String
    var model: String?
    var inputTokens: Double
    var outputTokens: Double
    var cacheReadInputTokens: Double
    var cacheCreationInputTokens: Double
    var reasoningTokens: Double
    var totalTokens: Double
    var durationMs: Double
    var estimatedCostUSD: Double?
    var usageIds: [String]
    var latestRecordedAt: Date?
}

struct MuseSessionUsageReducer {
    private struct RunAccum {
        var inputTokens = 0.0
        var outputTokens = 0.0
        var cachedTokens = 0.0
        var reasoningTokens = 0.0
        var cacheReadTokens = 0.0
        var cacheWriteTokens = 0.0
        var durationMs = 0.0
        var model: String?
        var usageIds: [String] = []
        var hasCompletedCache = false
    }

    let museSessionId: String
    let logPath: String
    private var seenEnvelopeKeys = Set<String>()
    private var seenUsageKeys = Set<String>()
    private var byRunId: [String: RunAccum] = [:]
    private(set) var latestRecordedAt: Date?

    init(museSessionId: String, logPath: String) {
        self.museSessionId = museSessionId
        self.logPath = logPath
    }

    mutating func ingestLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        ingestEnvelope(object)
    }

    /// `ingestLine` for a line's raw UTF-8, without building a String first.
    /// A line the parser rejects as it stands takes the String path, whose
    /// trimming and lossy decoding decide exactly as they always have.
    mutating func ingestLine(utf8 line: Data) {
        if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            ingestEnvelope(object)
        } else {
            ingestLine(String(decoding: line, as: UTF8.self))
        }
    }

    mutating func ingestEnvelope(_ envelope: [String: Any]) {
        let stream = envelope["stream"] as? [String: Any]
        let streamId = stringValue(stream?["id"]) ?? ""
        let sequence = finiteNumber(envelope["sequence"]).map { String(Int($0)) } ?? "0"
        let envelopeId = stringValue(envelope["id"])
        let dedupeKey = envelopeId ?? "\(streamId):\(sequence)"
        if seenEnvelopeKeys.contains(dedupeKey) { return }
        seenEnvelopeKeys.insert(dedupeKey)

        if let recorded = museRecordedAtDate(envelope["recorded_at"]) {
            if let previous = latestRecordedAt {
                latestRecordedAt = max(previous, recorded)
            } else {
                latestRecordedAt = recorded
            }
        }

        guard stringValue(envelope["payload_type"]) == "runtime.session",
              let payload = envelope["payload"] as? [String: Any],
              let event = payload["event"] as? [String: Any] else { return }

        let kind = stringValue(event["kind"])
        let runId = stringValue(payload["run_id"]) ?? "unknown"

        if kind == "goal_usage_attribution" {
            guard let record = event["record"] as? [String: Any],
                  stringValue(record["usage_family"]) == "provider",
                  let quantity = record["quantity"] as? [String: Any],
                  boolValue(quantity["reported"]) == true else { return }
            let usageId = stringValue(record["usage_id"]) ?? dedupeKey
            let usageKey = "\(logPath)::\(usageId)"
            if seenUsageKeys.contains(usageKey) { return }
            seenUsageKeys.insert(usageKey)

            var row = byRunId[runId] ?? RunAccum()
            row.inputTokens += nonNegative(finiteNumber(quantity["input_tokens"]))
            row.outputTokens += nonNegative(finiteNumber(quantity["output_tokens"]))
            row.cachedTokens += nonNegative(finiteNumber(quantity["cached_tokens"]))
            row.reasoningTokens += nonNegative(finiteNumber(quantity["reasoning_tokens"]))
            row.usageIds.append(usageId)
            byRunId[runId] = row
            return
        }

        if kind == "model_completed" {
            var row = byRunId[runId] ?? RunAccum()
            if let usage = event["usage"] as? [String: Any] {
                // Enrich only — tokens already counted from goal_usage_attribution.
                row.cacheReadTokens += nonNegative(finiteNumber(usage["cache_read_tokens"]))
                row.cacheWriteTokens += nonNegative(finiteNumber(usage["cache_write_tokens"]))
                row.hasCompletedCache = true
                if row.reasoningTokens <= 0 {
                    row.reasoningTokens = nonNegative(finiteNumber(usage["reasoning_tokens"]))
                }
            }
            row.durationMs += nonNegative(finiteNumber(event["duration_ms"]))
            if let model = stringValue(event["model"]) {
                row.model = model
            }
            byRunId[runId] = row
        }
    }

    func snapshot(rate: MuseModelRate? = nil) -> MuseMeterSnapshot {
        var inputTokens = 0.0
        var outputTokens = 0.0
        var cacheReadInputTokens = 0.0
        var cacheCreationInputTokens = 0.0
        var reasoningTokens = 0.0
        var durationMs = 0.0
        var model: String?
        var usageIds: [String] = []
        var anyCompletedCache = false
        var cachedTokensFallback = 0.0

        for row in byRunId.values {
            inputTokens += row.inputTokens
            outputTokens += row.outputTokens
            reasoningTokens += row.reasoningTokens
            durationMs += row.durationMs
            usageIds.append(contentsOf: row.usageIds)
            if let rowModel = row.model { model = rowModel }
            if row.hasCompletedCache {
                anyCompletedCache = true
                cacheReadInputTokens += row.cacheReadTokens
                cacheCreationInputTokens += row.cacheWriteTokens
            } else {
                cachedTokensFallback += row.cachedTokens
            }
        }
        if !anyCompletedCache, cachedTokensFallback > 0 {
            cacheReadInputTokens = cachedTokensFallback
        }

        let hasReported = !usageIds.isEmpty
        let estimatedCostUSD: Double? = {
            guard hasReported, let rate else { return nil }
            // Live Muse session metering: cacheCreation stays 0 (MuseUsage.ts).
            return MuseCostEstimator.estimateUSD(
                input: inputTokens,
                output: outputTokens,
                cacheRead: cacheReadInputTokens,
                cacheCreation: 0,
                rate: rate
            )
        }()

        return MuseMeterSnapshot(
            museSessionId: museSessionId,
            model: model,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadInputTokens: cacheReadInputTokens,
            cacheCreationInputTokens: cacheCreationInputTokens,
            reasoningTokens: reasoningTokens,
            totalTokens: inputTokens + outputTokens,
            durationMs: durationMs,
            estimatedCostUSD: estimatedCostUSD,
            usageIds: usageIds,
            latestRecordedAt: latestRecordedAt
        )
    }

    private func stringValue(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func finiteNumber(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number.isFinite ? number : nil
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            let double = number.doubleValue
            return double.isFinite ? double : nil
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let double = Double(trimmed), double.isFinite else { return nil }
            return double
        default:
            return nil
        }
    }

    private func boolValue(_ value: Any?) -> Bool? {
        switch value {
        case let flag as Bool:
            return flag
        case let number as NSNumber:
            return number.boolValue
        default:
            return nil
        }
    }

    private func nonNegative(_ value: Double?) -> Double {
        guard let value, value.isFinite, value > 0 else { return 0 }
        return value
    }

    /// Muse `recorded_at` is microseconds since epoch.
    private func museRecordedAtDate(_ value: Any?) -> Date? {
        guard let raw = finiteNumber(value), raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw / 1_000_000)
    }
}

struct MuseLocalUsageSummary {
    struct CostObservation {
        let timestamp: Date
        let costUSD: Double
    }

    let currentMonthCostUSD: Double
    let last30DaysCostUSD: Double
    let inputTokens: Double
    let outputTokens: Double
    let cachedTokens: Double
    let events: [UsageEvent]
    let analyticsBuckets: [UsageAnalyticsBucket]
    let costObservations: [CostObservation]
    /// True when the Muse data home folder exists (even with zero sessions).
    let dataHomeConfigured: Bool

    func costUSD(since date: Date) -> Double {
        costObservations
            .filter { $0.timestamp > date }
            .reduce(0) { $0 + $1.costUSD }
    }
}

enum MuseLocalUsageReader {
    private static let maxSessionFiles = 5_000
    /// Full-file read / streaming prefix budget.
    private static let maxPrefixBytes = 8 * 1_024 * 1_024
    /// Skip session files larger than this entirely.
    private static let maxHardSkipBytes = 32 * 1_024 * 1_024
    private static let parseCacheProvider = "museSession"

    /// What one session file reports, before pricing. Rates are applied on
    /// every read, so a catalog change reprices sessions without re-parsing
    /// them; the file itself is parsed only when it changes.
    struct SessionUsage: Codable, Equatable {
        let model: String?
        let inputTokens: Double
        let outputTokens: Double
        let cacheReadInputTokens: Double
        /// Provider-reported attributions; zero means the session is skipped.
        let reportedUsageCount: Int
        let latestRecordedAt: Date?

        enum CodingKeys: String, CodingKey {
            case model = "m"
            case inputTokens = "i"
            case outputTokens = "o"
            case cacheReadInputTokens = "c"
            case reportedUsageCount = "u"
            case latestRecordedAt = "r"
        }
    }

    private struct DailyKey: Hashable {
        let date: Date
        let model: String
    }

    private struct DailyValue {
        var input = 0.0
        var output = 0.0
        var cached = 0.0
        var requests = 0.0
        var cost = 0.0
    }

    /// session.jsonl bytes: the whole file up to `maximumBytes`, otherwise the
    /// leading `maximumBytes` cut back to its last newline. Empty when no
    /// complete line remains; nil only when the file cannot be read, which is
    /// worth retrying rather than caching.
    static func sessionJSONLData(at url: URL, maximumBytes: Int) -> Data? {
        if let data = boundedFileData(at: url, maximumBytes: maximumBytes) {
            return data
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: maximumBytes)
        guard data.count >= maximumBytes else { return data }
        // Only a truncated prefix read drops its trailing incomplete line.
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return Data() }
        return data[data.startIndex..<lastNewline]
    }

    /// Calls `body` with each line of `data`, split exactly where
    /// `split(whereSeparator: \.isNewline)` splits its decoded text: at LF,
    /// VT, FF, CR, NEL, LINE SEPARATOR and PARAGRAPH SEPARATOR, skipping
    /// empty lines. Each of those always forms its own grapheme (CR LF
    /// aside, which yields an empty line here), and UTF-8 never hides one
    /// inside another sequence, so scanning bytes finds the same breaks
    /// without walking a multi-megabyte file Character by Character.
    static func forEachLine(in data: Data, _ body: (Data) -> Void) {
        var lines: [Range<Int>] = []
        data.withUnsafeBytes { bytes in
            var lineStart = 0
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                let separatorLength: Int
                if byte >= 0x0A, byte <= 0x0D {
                    separatorLength = 1
                } else if byte == 0xC2, index + 1 < bytes.count, bytes[index + 1] == 0x85 {
                    separatorLength = 2
                } else if byte == 0xE2, index + 2 < bytes.count, bytes[index + 1] == 0x80,
                          bytes[index + 2] == 0xA8 || bytes[index + 2] == 0xA9 {
                    separatorLength = 3
                } else {
                    index += 1
                    continue
                }
                if index > lineStart { lines.append(lineStart..<index) }
                index += separatorLength
                lineStart = index
            }
            if bytes.count > lineStart { lines.append(lineStart..<bytes.count) }
        }
        for line in lines {
            body(data[(data.startIndex + line.lowerBound)..<(data.startIndex + line.upperBound)])
        }
    }

    /// Reduces one session file. Nil when it cannot be read.
    static func sessionUsage(at url: URL) -> SessionUsage? {
        guard let data = sessionJSONLData(at: url, maximumBytes: maxPrefixBytes) else { return nil }
        var reducer = MuseSessionUsageReducer(
            museSessionId: url.deletingLastPathComponent().lastPathComponent,
            logPath: url.path
        )
        forEachLine(in: data) { reducer.ingestLine(utf8: $0) }
        let snapshot = reducer.snapshot(rate: nil)
        return SessionUsage(
            model: snapshot.model,
            inputTokens: snapshot.inputTokens,
            outputTokens: snapshot.outputTokens,
            cacheReadInputTokens: snapshot.cacheReadInputTokens,
            reportedUsageCount: snapshot.usageIds.count,
            latestRecordedAt: snapshot.latestRecordedAt
        )
    }

    static func read(
        rootURL: URL,
        now: Date = Date(),
        parseCache: TelemetryParseCache = .shared
    ) -> MuseLocalUsageSummary? {
        let dataHome = normalizedMuseDataHomeURL(rootURL)
        let sessionsRoot = dataHome.appendingPathComponent("sessions", isDirectory: true)
        let dataHomeConfigured = FileManager.default.fileExists(atPath: dataHome.path)
        guard dataHomeConfigured else { return nil }

        // Soft Meta / TaskWraith $15 budget resets on the local calendar month.
        let calendar = Calendar.current
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now))
            ?? calendar.startOfDay(for: now)
        let thirtyDayCutoff = now.addingTimeInterval(-30 * 86_400)
        let scanCutoff = now.addingTimeInterval(-40 * 86_400)

        var candidates: [(url: URL, modified: Date, size: Int)] = []
        if FileManager.default.fileExists(atPath: sessionsRoot.path),
           let enumerator = FileManager.default.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
           ) {
            for case let fileURL as URL in enumerator {
                guard fileURL.lastPathComponent == "session.jsonl" else { continue }
                let values = try? fileURL.resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
                )
                guard values?.isRegularFile == true else { continue }
                if let size = values?.fileSize, size > maxHardSkipBytes { continue }
                let modified = values?.contentModificationDate ?? .distantPast
                if modified < scanCutoff { continue }
                candidates.append((fileURL, modified, values?.fileSize ?? 0))
            }
        }

        candidates.sort { $0.modified > $1.modified }
        var daily: [DailyKey: DailyValue] = [:]
        var events: [UsageEvent] = []
        var costObservations: [MuseLocalUsageSummary.CostObservation] = []
        // One catalog read per model per scan rather than one per session.
        var ratesByModel: [String: MuseModelRate] = [:]

        // Sessions are append-only, so only the one being written to changes
        // between refreshes; every other file is served from the cache.
        parseCache.prune(provider: parseCacheProvider, keepingNewest: max(candidates.count * 2, 512))
        defer { parseCache.persist() }

        for candidate in candidates.prefix(maxSessionFiles) {
            let usage: SessionUsage
            if let cached = parseCache.value(
                SessionUsage.self,
                provider: parseCacheProvider,
                path: candidate.url.path,
                modifiedAt: candidate.modified,
                size: candidate.size
            ) {
                usage = cached
            } else {
                guard let parsed = sessionUsage(at: candidate.url) else { continue }
                parseCache.store(
                    parsed,
                    provider: parseCacheProvider,
                    path: candidate.url.path,
                    modifiedAt: candidate.modified,
                    size: candidate.size
                )
                usage = parsed
            }

            guard usage.reportedUsageCount > 0 else { continue }
            let model = usage.model ?? "muse-spark-1.2"
            let rate: MuseModelRate
            if let known = ratesByModel[model] {
                rate = known
            } else {
                rate = MuseModelCatalogRateLoader.load(from: dataHome, modelId: model)
                    ?? MuseModelRate.defaultRate(for: model)
                ratesByModel[model] = rate
            }
            let timestamp = usage.latestRecordedAt ?? candidate.modified
            guard timestamp >= scanCutoff else { continue }

            // Live Muse session metering: cacheCreation stays 0 (MuseUsage.ts).
            let cost = MuseCostEstimator.estimateUSD(
                input: usage.inputTokens,
                output: usage.outputTokens,
                cacheRead: usage.cacheReadInputTokens,
                cacheCreation: 0,
                rate: rate
            )
            let day = calendar.startOfDay(for: timestamp)
            let key = DailyKey(date: day, model: model)
            var value = daily[key] ?? DailyValue()
            value.input += usage.inputTokens
            value.output += usage.outputTokens
            value.cached += usage.cacheReadInputTokens
            value.requests += 1
            value.cost += cost
            daily[key] = value
            costObservations.append(.init(timestamp: timestamp, costUSD: cost))
            let tokens = usage.inputTokens + usage.outputTokens
            events.append(
                UsageEvent(
                    timestamp: timestamp,
                    tokens: tokens > 0 ? tokens : nil,
                    model: model,
                    type: .telemetry
                )
            )
        }

        let buckets = daily.map { key, value in
            UsageAnalyticsBucket(
                startDate: key.date,
                endDate: calendar.date(byAdding: .day, value: 1, to: key.date)
                    ?? key.date.addingTimeInterval(86_400),
                model: key.model,
                // Muse reports cache reads inside input. Analytics buckets use
                // disjoint categories so cached tokens are counted only once.
                inputTokens: max(0, value.input - value.cached),
                outputTokens: value.output,
                cachedInputTokens: value.cached,
                requests: value.requests,
                costUSD: value.cost,
                source: .localEstimate,
                note: "Muse session tokens (cache separated) × catalog rates"
            )
        }.sorted { $0.startDate > $1.startDate }

        return MuseLocalUsageSummary(
            currentMonthCostUSD: buckets
                .filter { $0.startDate >= monthStart }
                .compactMap(\.costUSD)
                .reduce(0, +),
            last30DaysCostUSD: buckets
                .filter { $0.endDate >= thirtyDayCutoff }
                .compactMap(\.costUSD)
                .reduce(0, +),
            // Keep this legacy summary's input total cache-inclusive.
            inputTokens: buckets.reduce(0) { $0 + $1.inputTokens + $1.cachedInputTokens },
            outputTokens: buckets.reduce(0) { $0 + $1.outputTokens },
            cachedTokens: buckets.reduce(0) { $0 + $1.cachedInputTokens },
            events: events.sorted { $0.timestamp > $1.timestamp },
            analyticsBuckets: buckets,
            costObservations: costObservations,
            dataHomeConfigured: true
        )
    }
}

enum MetaBillingReset {
    /// First instant of the next local calendar month (TaskWraith soft-budget reset).
    static func nextResetDate(from now: Date, calendar: Calendar = .current) -> Date {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now))
            ?? calendar.startOfDay(for: now)
        return calendar.date(byAdding: .month, value: 1, to: monthStart)
            ?? now.addingTimeInterval(30 * 86_400)
    }
}

/// Accumulates post-anchor Muse projected spend on top of a Meta console "Spend to date" reading.
enum MetaSpendWatermarkStore {
    struct Adjustment {
        let spend: Double
        let localIncrement: Double
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let signatureKey = "meta.spendWatermark.signature"
    private static let localCostKey = "meta.spendWatermark.localCostUSD"
    private static let localMonthKey = "meta.spendWatermark.localCostMonth"
    private static let accumulatedCostKey = "meta.spendWatermark.accumulatedLocalCostUSD"
    private static let hasBaselineKey = "meta.spendWatermark.hasLocalBaseline"

    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    /// Converts a USD amount into the user's billing currency using the same rates as spend accumulation.
    static func amountInCurrency(_ usd: Double, currency: String) -> Double? {
        guard let rate = unitsPerUSD[currency.uppercased()] else { return nil }
        return usd * rate
    }

    static func adjustment(
        anchoredSpend: Double,
        currentLocalSpendUSD: Double?,
        currency: String,
        signature: String,
        initialLocalIncrementUSD: Double = 0,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Adjustment {
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return Adjustment(spend: anchoredSpend, localIncrement: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard defaults.string(forKey: signatureKey) == signature else {
            defaults.set(signature, forKey: signatureKey)
            let recoveredIncrement = max(initialLocalIncrementUSD, 0)
            defaults.set(recoveredIncrement, forKey: accumulatedCostKey)
            if let currentLocalSpendUSD {
                defaults.set(currentLocalSpendUSD, forKey: localCostKey)
                defaults.set(monthKey(for: now), forKey: localMonthKey)
                defaults.set(true, forKey: hasBaselineKey)
            } else {
                defaults.removeObject(forKey: localCostKey)
                defaults.removeObject(forKey: localMonthKey)
                defaults.set(false, forKey: hasBaselineKey)
            }
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: recoveredIncrement,
                conversionRate: conversionRate
            )
        }

        var accumulated = defaults.double(forKey: accumulatedCostKey)
        guard let currentLocalSpendUSD else {
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }
        let currentMonth = monthKey(for: now)
        guard defaults.bool(forKey: hasBaselineKey) else {
            if defaults.object(forKey: localCostKey) != nil {
                let legacyBaseline = defaults.double(forKey: localCostKey)
                accumulated += max(currentLocalSpendUSD - legacyBaseline, 0)
                defaults.set(accumulated, forKey: accumulatedCostKey)
            } else if initialLocalIncrementUSD > accumulated {
                accumulated = initialLocalIncrementUSD
                defaults.set(accumulated, forKey: accumulatedCostKey)
            }
            defaults.set(currentLocalSpendUSD, forKey: localCostKey)
            defaults.set(currentMonth, forKey: localMonthKey)
            defaults.set(true, forKey: hasBaselineKey)
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let previousLocalCost = defaults.double(forKey: localCostKey)
        let storedLocalCost: Double
        if defaults.string(forKey: localMonthKey) == currentMonth {
            accumulated += max(currentLocalSpendUSD - previousLocalCost, 0)
            storedLocalCost = max(currentLocalSpendUSD, previousLocalCost)
        } else {
            // The local month-to-date counter restarted. Preserve previously
            // accumulated post-anchor spend and begin with the new month.
            accumulated += currentLocalSpendUSD
            storedLocalCost = currentLocalSpendUSD
        }
        defaults.set(storedLocalCost, forKey: localCostKey)
        defaults.set(currentMonth, forKey: localMonthKey)
        defaults.set(accumulated, forKey: accumulatedCostKey)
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
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Double {
        adjustment(
            anchoredSpend: anchoredSpend,
            currentLocalSpendUSD: currentLocalSpendUSD,
            currency: currency,
            signature: signature,
            initialLocalIncrementUSD: initialLocalIncrementUSD,
            now: now,
            defaults: overrideDefaults
        ).spend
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

    /// Soft Meta budget resets on the local calendar month.
    private static func monthKey(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
}

/// Auto-decrements a manual Meta remaining-balance anchor by post-anchor Muse observed spend.
enum MetaRemainingWatermarkStore {
    struct Adjustment {
        let effectiveRemaining: Double
        /// Amount subtracted from remaining in billing currency (USD/EUR/GBP) due to local Muse spend since the anchor.
        let localDecrementUSD: Double
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let signatureKey = "meta.remainingWatermark.signature"
    private static let observedKey = "meta.remainingWatermark.observedMonthUSD"
    private static let monthKeyName = "meta.remainingWatermark.localMonth"
    private static let accumulatedKey = "meta.remainingWatermark.accumulatedDecrementUSD"

    /// Same FX table as `MetaSpendWatermarkStore` (USD=1, EUR=0.92, GBP=0.79).
    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    static func adjustment(
        anchoredRemaining: Double,
        currentObservedMonthUSD: Double?,
        currency: String,
        signature: String,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Adjustment {
        // Unknown billing currency: keep the console remaining as-is (no auto-decrement).
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return Adjustment(effectiveRemaining: max(0, anchoredRemaining), localDecrementUSD: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard defaults.string(forKey: signatureKey) == signature else {
            defaults.set(signature, forKey: signatureKey)
            defaults.set(0.0, forKey: accumulatedKey)
            if let currentObservedMonthUSD {
                defaults.set(currentObservedMonthUSD, forKey: observedKey)
                defaults.set(monthKey(for: now), forKey: monthKeyName)
            } else {
                defaults.removeObject(forKey: observedKey)
                defaults.removeObject(forKey: monthKeyName)
            }
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: 0,
                conversionRate: conversionRate
            )
        }

        var accumulated = max(defaults.double(forKey: accumulatedKey), 0)
        guard let currentObservedMonthUSD else {
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let currentMonth = monthKey(for: now)
        guard defaults.string(forKey: monthKeyName) == currentMonth else {
            // Local month-to-date restarted. Preserve previously accumulated drain and
            // treat the new month's observed MTD as a fresh increment from zero.
            accumulated += max(currentObservedMonthUSD, 0)
            defaults.set(accumulated, forKey: accumulatedKey)
            defaults.set(currentObservedMonthUSD, forKey: observedKey)
            defaults.set(currentMonth, forKey: monthKeyName)
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        if defaults.object(forKey: observedKey) == nil {
            defaults.set(currentObservedMonthUSD, forKey: observedKey)
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let previousObserved = defaults.double(forKey: observedKey)
        accumulated += max(currentObservedMonthUSD - previousObserved, 0)
        let storedObserved = max(currentObservedMonthUSD, previousObserved)
        defaults.set(storedObserved, forKey: observedKey)
        defaults.set(currentMonth, forKey: monthKeyName)
        defaults.set(accumulated, forKey: accumulatedKey)
        return result(
            anchoredRemaining: anchoredRemaining,
            accumulatedUSD: accumulated,
            conversionRate: conversionRate
        )
    }

    private static func result(
        anchoredRemaining: Double,
        accumulatedUSD: Double,
        conversionRate: Double
    ) -> Adjustment {
        // Accumulated Muse deltas stay in USD; convert to billing currency for display.
        let localDecrementInCurrency = max(accumulatedUSD, 0) * conversionRate
        return Adjustment(
            effectiveRemaining: max(0, anchoredRemaining - localDecrementInCurrency),
            localDecrementUSD: localDecrementInCurrency
        )
    }

    private static func monthKey(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
}

