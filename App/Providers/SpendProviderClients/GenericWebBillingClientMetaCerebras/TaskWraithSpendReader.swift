import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Generic Web Billing Client (Meta / Cerebras)

/// A balance reading scraped from a provider's billing page. `balance` is the
/// current available credit; `spend` is the billing-period spend when the page
/// exposes it; `periodEnd` is the next reset when the page exposes it.
// MARK: - TaskWraithSpendReader

enum TaskWraithSpendReader {
    private struct Record: Decodable {
        let provider: String?
        let model: String?
        let timestamp: Double?
        let inputTokens: Double?
        let outputTokens: Double?
        let cacheReadInputTokens: Double?
        let cacheCreationInputTokens: Double?
        let usageKind: String?

        enum CodingKeys: String, CodingKey {
            case provider, model, timestamp, inputTokens, outputTokens
            case cacheReadInputTokens, cacheCreationInputTokens, usageKind
        }
    }

    private struct Rate {
        let input: Double
        let output: Double
        let cachedInput: Double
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

    static func read(provider: ProviderID, now: Date = Date()) -> TaskWraithSpendSummary? {
        guard let scoped = AGBenchBookmarkStore.startAccess() else { return nil }
        defer { scoped.stop() }
        let fileURL = scoped.url.lastPathComponent == "usage.json"
            ? scoped.url
            : scoped.url.appendingPathComponent("usage.json")
        guard let data = boundedFileData(at: fileURL, maximumBytes: 32 * 1_024 * 1_024) else {
            return nil
        }
        return parse(data: data, provider: provider, now: now)
    }

    static func parse(data: Data, provider: ProviderID, now: Date = Date()) -> TaskWraithSpendSummary? {
        guard provider == .deepseek || provider == .cerebras || provider == .meta,
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return nil }

        let cutoff = now.addingTimeInterval(-35 * 86_400)
        var daily: [DailyKey: DailyValue] = [:]
        var events: [UsageEvent] = []
        let isMeta = provider == .meta
        for record in records {
            let timestampMs = record.timestamp
            let timestamp: Date
            let model: String
            let input: Double
            let output: Double
            let cached: Double
            let cacheCreation: Double
            let cost: Double

            if isMeta {
                guard record.provider?.lowercased() == "muse",
                      let timestampMs else { continue }
                if record.usageKind?.lowercased() == "reset_hint" { continue }
                timestamp = Date(timeIntervalSince1970: timestampMs / 1_000)
                guard timestamp >= cutoff else { continue }
                model = record.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? "muse-spark-1.2"
                input = max(record.inputTokens ?? 0, 0)
                output = max(record.outputTokens ?? 0, 0)
                cached = max(record.cacheReadInputTokens ?? 0, 0)
                cacheCreation = max(record.cacheCreationInputTokens ?? 0, 0)
                let home = museDefaultDataHomeURL()
                let rate = MuseModelCatalogRateLoader.load(from: home, modelId: model)
                    ?? MuseModelRate.defaultRate(for: model)
                cost = MuseCostEstimator.estimateUSD(
                    input: input,
                    output: output,
                    cacheRead: cached,
                    cacheCreation: cacheCreation,
                    rate: rate
                )
            } else {
                guard record.provider?.lowercased() == "pi",
                      let lowered = record.model?.lowercased(),
                      lowered.hasPrefix(provider == .deepseek ? "deepseek/" : "cerebras/"),
                      let timestampMs,
                      let rate = rate(for: lowered) else { continue }
                timestamp = Date(timeIntervalSince1970: timestampMs / 1_000)
                guard timestamp >= cutoff else { continue }
                model = lowered
                input = max(record.inputTokens ?? 0, 0)
                output = max(record.outputTokens ?? 0, 0)
                cached = max(record.cacheReadInputTokens ?? 0, 0)
                cacheCreation = max(record.cacheCreationInputTokens ?? 0, 0)
                cost = (input + cacheCreation) / 1_000_000 * rate.input
                    + output / 1_000_000 * rate.output
                    + cached / 1_000_000 * rate.cachedInput
            }

            let dayCalendar = isMeta ? Calendar.current : utcCalendar
            let date = dayCalendar.startOfDay(for: timestamp)
            let key = DailyKey(date: date, model: model)
            var value = daily[key] ?? DailyValue()
            value.input += isMeta ? input : input + cacheCreation
            value.output += output
            value.cached += cached
            value.requests += 1
            value.cost += cost
            daily[key] = value
            let tokenTotal = input + output + cached + (isMeta ? 0 : cacheCreation)
            events.append(
                UsageEvent(
                    timestamp: timestamp,
                    tokens: tokenTotal > 0 ? tokenTotal : nil,
                    model: model,
                    type: .telemetry
                )
            )
        }

        guard !daily.isEmpty else { return nil }
        let bucketCalendar = isMeta ? Calendar.current : utcCalendar
        let note = isMeta
            ? "Muse session tokens × catalog rates"
            : "TaskWraith tokens priced with vendor rates checked 2026-08-01"
        let buckets = daily.map { key, value in
            UsageAnalyticsBucket(
                startDate: key.date,
                endDate: bucketCalendar.date(byAdding: .day, value: 1, to: key.date)
                    ?? key.date.addingTimeInterval(86_400),
                model: key.model,
                inputTokens: value.input,
                outputTokens: value.output,
                cachedInputTokens: value.cached,
                requests: value.requests,
                costUSD: value.cost,
                source: .localEstimate,
                note: note
            )
        }.sorted { $0.startDate > $1.startDate }
        // Meta soft $15 budget matches TaskWraith: local calendar month, not UTC.
        let monthCalendar = isMeta ? Calendar.current : utcCalendar
        let monthStart = monthCalendar.date(
            from: monthCalendar.dateComponents([.year, .month], from: now)
        ) ?? monthCalendar.startOfDay(for: now)
        return TaskWraithSpendSummary(
            currentMonthCostUSD: buckets
                .filter { $0.startDate >= monthStart }
                .compactMap(\.costUSD)
                .reduce(0, +),
            last35DaysCostUSD: buckets.compactMap(\.costUSD).reduce(0, +),
            events: events.sorted { $0.timestamp > $1.timestamp },
            analyticsBuckets: buckets
        )
    }

    private static func rate(for model: String) -> Rate? {
        switch model {
        case "deepseek/deepseek-v4-flash":
            return Rate(input: 0.14, output: 0.28, cachedInput: 0.0028)
        case "deepseek/deepseek-v4-pro":
            return Rate(input: 0.435, output: 0.87, cachedInput: 0.003625)
        case "cerebras/gpt-oss-120b":
            return Rate(input: 0.35, output: 0.75, cachedInput: 0.35)
        case "cerebras/zai-glm-4.7":
            return Rate(input: 2.25, output: 2.75, cachedInput: 2.25)
        default:
            return nil
        }
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
}






