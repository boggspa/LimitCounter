import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseLocalUsageReader

extension MuseLocalUsageReader {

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
