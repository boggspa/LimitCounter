import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseLocalUsageReader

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

