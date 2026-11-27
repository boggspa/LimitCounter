import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - OpenAI Usage Client

/// Real adapter for OpenAI's official organization usage and project rate limit APIs.
/// Requires an OpenAI admin API key plus a project ID entered by the user.
public struct OpenAIUsageProviderClient: ProviderClient {
    public let providerID: ProviderID = .openaiAPI

    private let session: URLSession
    private let decoder = JSONDecoder()
    private let utcCalendar: Calendar

    public init(session: URLSession = .shared) {
        self.session = session
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        self.utcCalendar = calendar
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let credentials else { throw ProviderFetchError.notConfigured }
        guard let adminKey = credentials.normalizedAccessToken else { throw ProviderFetchError.notConfigured }
        guard let projectID = credentials.normalizedAccountIdentifier else {
            throw ProviderFetchError.notConfigured
        }

        let baseURL = try resolvedBaseURL(customEndpoint: credentials.normalizedCustomEndpoint)
        let now = Date()
        let startOfDay = utcCalendar.startOfDay(for: now)
        let startOfMinute = utcCalendar.date(
            from: utcCalendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        ) ?? now
        let thirtyDayStart = utcCalendar.date(byAdding: .day, value: -29, to: startOfDay) ?? startOfDay

        async let rateLimits = fetchRateLimits(
            baseURL: baseURL,
            adminKey: adminKey,
            projectID: projectID
        )

        async let dailyUsagePage = fetchCompletionsUsage(
            baseURL: baseURL,
            adminKey: adminKey,
            startTime: startOfDay,
            endTime: now,
            bucketWidth: "1d",
            limit: 1,
            projectID: projectID
        )

        async let minuteUsagePage = fetchCompletionsUsage(
            baseURL: baseURL,
            adminKey: adminKey,
            startTime: startOfMinute,
            endTime: now,
            bucketWidth: "1m",
            limit: 1,
            projectID: projectID
        )

        async let analyticsBuckets = fetchAnalyticsBuckets(
            baseURL: baseURL,
            adminKey: adminKey,
            projectID: projectID,
            startTime: thirtyDayStart,
            endTime: now,
            now: now
        )

        let (fetchedRateLimits, fetchedDailyUsagePage, fetchedMinuteUsagePage) = try await (
            rateLimits,
            dailyUsagePage,
            minuteUsagePage
        )
        let fetchedAnalyticsBuckets = await analyticsBuckets

        guard !fetchedRateLimits.data.isEmpty else {
            throw ProviderFetchError.parsingError("No project rate limits were returned for this OpenAI project.")
        }

        let dailyUsageByModel = usageByModel(from: fetchedDailyUsagePage.data)
        let minuteUsageByModel = usageByModel(from: fetchedMinuteUsagePage.data)

        let selectedRateLimit = chooseDisplayRateLimit(
            from: fetchedRateLimits.data,
            dailyUsageByModel: dailyUsageByModel,
            minuteUsageByModel: minuteUsageByModel
        )

        let dailyUsage = dailyUsageByModel[selectedRateLimit.model] ?? .zero
        let minuteUsage = minuteUsageByModel[selectedRateLimit.model] ?? .zero

        let nextUTCDay = utcCalendar.date(byAdding: .day, value: 1, to: startOfDay)
        let nextUTCMinute = utcCalendar.date(byAdding: .minute, value: 1, to: startOfMinute)
        let projectSubtitle = "Project \(shortProjectID(projectID))"
        var windows: [QuotaWindow] = []
        let stats = analyticsStats(from: fetchedAnalyticsBuckets, now: now)
        let events = analyticsEvents(from: fetchedAnalyticsBuckets)

        if let dailyLimit = selectedRateLimit.maxRequestsPer1Day {
            windows.append(
                QuotaWindow(
                    label: "Requests / Day",
                    windowKind: .daily,
                    used: dailyUsage.requests,
                    total: dailyLimit,
                    resetDate: nextUTCDay,
                    unit: "req",
                    subtitle: "\(displayModelName(selectedRateLimit.model)) • \(projectSubtitle)"
                )
            )
        }

        windows.append(
            QuotaWindow(
                label: "Requests / Min",
                windowKind: .custom,
                used: minuteUsage.requests,
                total: selectedRateLimit.maxRequestsPer1Minute,
                resetDate: nextUTCMinute,
                unit: "req",
                subtitle: "\(displayModelName(selectedRateLimit.model)) • current UTC minute"
            )
        )

        windows.append(
            QuotaWindow(
                label: "Tokens / Min",
                windowKind: .custom,
                used: minuteUsage.tokens,
                total: selectedRateLimit.maxTokensPer1Minute,
                resetDate: nextUTCMinute,
                unit: "tok",
                subtitle: "\(displayModelName(selectedRateLimit.model)) • current UTC minute"
            )
        )

        let sortedEvents = events.sorted { $0.timestamp > $1.timestamp }
        let cappedEvents = Array(sortedEvents.prefix(1000))

        return QuotaSnapshot(
            providerID: .openaiAPI,
            displayName: "OpenAI API",
            planName: displayModelName(selectedRateLimit.model),
            windows: windows,
            stats: stats,
            events: cappedEvents,
            analyticsBuckets: fetchedAnalyticsBuckets,
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func fetchRateLimits(
        baseURL: URL,
        adminKey: String,
        projectID: String
    ) async throws -> OpenAIRateLimitListResponse {
        let requestURL = makeURL(
            baseURL: baseURL,
            pathComponents: ["organization", "projects", projectID, "rate_limits"],
            queryItems: [URLQueryItem(name: "limit", value: "100")]
        )
        let data = try await fetchData(from: requestURL, bearerToken: adminKey)

        do {
            return try decoder.decode(OpenAIRateLimitListResponse.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to decode OpenAI rate limits response.")
        }
    }

    private func fetchCompletionsUsage(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String,
        page: String? = nil
    ) async throws -> OpenAIUsageBucketPage {
        var queryItems = [
            URLQueryItem(name: "start_time", value: String(Int(startTime.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(endTime.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: bucketWidth),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "project_ids", value: projectID),
            URLQueryItem(name: "group_by", value: "model")
        ]
        if let page {
            queryItems.append(URLQueryItem(name: "page", value: page))
        }
        let requestURL = makeURL(
            baseURL: baseURL,
            pathComponents: ["organization", "usage", "completions"],
            queryItems: queryItems
        )
        let data = try await fetchData(from: requestURL, bearerToken: adminKey)

        do {
            return try decoder.decode(OpenAIUsageBucketPage.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to decode OpenAI completions usage response.")
        }
    }

    private func fetchAllCompletionsUsageBuckets(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String
    ) async throws -> [OpenAIUsageBucket] {
        var allBuckets: [OpenAIUsageBucket] = []
        var nextPage: String?

        repeat {
            let page = try await fetchCompletionsUsage(
                baseURL: baseURL,
                adminKey: adminKey,
                startTime: startTime,
                endTime: endTime,
                bucketWidth: bucketWidth,
                limit: limit,
                projectID: projectID,
                page: nextPage
            )
            allBuckets.append(contentsOf: page.data)
            nextPage = page.hasMore ? page.nextPage : nil
        } while nextPage != nil

        return allBuckets
    }

    private func fetchCosts(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String,
        page: String? = nil
    ) async throws -> OpenAICostBucketPage {
        var queryItems = [
            URLQueryItem(name: "start_time", value: String(Int(startTime.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(endTime.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: bucketWidth),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "project_ids", value: projectID)
        ]
        if let page {
            queryItems.append(URLQueryItem(name: "page", value: page))
        }

        let requestURL = makeURL(
            baseURL: baseURL,
            pathComponents: ["organization", "costs"],
            queryItems: queryItems
        )
        let data = try await fetchData(from: requestURL, bearerToken: adminKey)

        do {
            return try decoder.decode(OpenAICostBucketPage.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to decode OpenAI costs response.")
        }
    }

    private func fetchAllCostBuckets(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String
    ) async throws -> [OpenAICostBucket] {
        var allBuckets: [OpenAICostBucket] = []
        var nextPage: String?

        repeat {
            let page = try await fetchCosts(
                baseURL: baseURL,
                adminKey: adminKey,
                startTime: startTime,
                endTime: endTime,
                bucketWidth: bucketWidth,
                limit: limit,
                projectID: projectID,
                page: nextPage
            )
            allBuckets.append(contentsOf: page.data)
            nextPage = page.hasMore ? page.nextPage : nil
        } while nextPage != nil

        return allBuckets
    }

    private func fetchAnalyticsBuckets(
        baseURL: URL,
        adminKey: String,
        projectID: String,
        startTime: Date,
        endTime: Date,
        now: Date
    ) async -> [UsageAnalyticsBucket] {
        async let usageResult: Result<[OpenAIUsageBucket], Error> = {
            do {
                let buckets = try await fetchAllCompletionsUsageBuckets(
                    baseURL: baseURL,
                    adminKey: adminKey,
                    startTime: startTime,
                    endTime: endTime,
                    bucketWidth: "1d",
                    limit: 30,
                    projectID: projectID
                )
                return .success(buckets)
            } catch {
                return .failure(error)
            }
        }()

        async let costResult: Result<[OpenAICostBucket], Error> = {
            do {
                let buckets = try await fetchAllCostBuckets(
                    baseURL: baseURL,
                    adminKey: adminKey,
                    startTime: startTime,
                    endTime: endTime,
                    bucketWidth: "1d",
                    limit: 30,
                    projectID: projectID
                )
                return .success(buckets)
            } catch {
                return .failure(error)
            }
        }()

        let (usageOutcome, costOutcome) = await (usageResult, costResult)

        let usageBuckets: [OpenAIUsageBucket]
        switch usageOutcome {
        case .success(let buckets):
            usageBuckets = buckets
        case .failure(let error):
            print("[OpenAIUsageProvider] Usage analytics fetch skipped: \(error.localizedDescription)")
            usageBuckets = []
        }

        let costBuckets: [OpenAICostBucket]
        switch costOutcome {
        case .success(let buckets):
            costBuckets = buckets
        case .failure(let error):
            print("[OpenAIUsageProvider] Cost analytics fetch skipped: \(error.localizedDescription)")
            costBuckets = []
        }

        return analyticsBuckets(
            usageBuckets: usageBuckets,
            costBuckets: costBuckets,
            fallbackProjectID: projectID,
            now: now
        )
    }

    private func fetchData(from url: URL, bearerToken: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse

        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }

        switch httpResponse.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            throw ProviderFetchError.invalidCredential
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            let message = (try? decoder.decode(OpenAIErrorEnvelope.self, from: data).error.message)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw ProviderFetchError.parsingError(message)
        }
    }

    private func resolvedBaseURL(customEndpoint: String?) throws -> URL {
        let rawValue = customEndpoint ?? "https://api.openai.com/v1"
        guard var url = URL(string: rawValue) else {
            throw ProviderFetchError.parsingError("Custom OpenAI endpoint is not a valid URL.")
        }
        if url.path.isEmpty || url.path == "/" {
            url.appendPathComponent("v1")
        }
        return url
    }

    private func makeURL(
        baseURL: URL,
        pathComponents: [String],
        queryItems: [URLQueryItem]
    ) -> URL {
        var url = baseURL
        for component in pathComponents {
            url.appendPathComponent(component)
        }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems
        return components?.url ?? url
    }

    private func usageByModel(from buckets: [OpenAIUsageBucket]) -> [String: OpenAIUsageTotals] {
        var aggregated: [String: OpenAIUsageTotals] = [:]

        for bucket in buckets {
            for result in bucket.results {
                let model = result.model ?? "All models"
                var current = aggregated[model] ?? .zero
                current.requests += result.numModelRequests
                current.tokens += result.totalTokens
                aggregated[model] = current
            }
        }

        return aggregated
    }

    private func analyticsBuckets(
        usageBuckets: [OpenAIUsageBucket],
        costBuckets: [OpenAICostBucket],
        fallbackProjectID: String,
        now: Date
    ) -> [UsageAnalyticsBucket] {
        var buckets: [UsageAnalyticsBucket] = []

        for bucket in usageBuckets {
            let startDate = Date(timeIntervalSince1970: bucket.startTime)
            let endDate = Date(timeIntervalSince1970: bucket.endTime)

            for result in bucket.results {
                let model = normalizedModelName(result.model)
                let projectID = result.projectID ?? fallbackProjectID
                let cachedTokens = result.inputCachedTokens ?? 0
                let uncachedInput = max(0, result.inputTokens - cachedTokens)
                let analyticsBucket = UsageAnalyticsBucket(
                    startDate: startDate,
                    endDate: endDate,
                    model: model,
                    projectID: projectID,
                    inputTokens: uncachedInput,
                    outputTokens: result.outputTokens + (result.outputAudioTokens ?? 0),
                    cachedInputTokens: cachedTokens + (result.inputAudioTokens ?? 0),
                    requests: result.numModelRequests,
                    costUSD: nil,
                    source: .officialAPI
                )
                if analyticsBucket.hasUsage {
                    buckets.append(analyticsBucket)
                }
            }
        }

        for bucket in costBuckets {
            let startDate = Date(timeIntervalSince1970: bucket.startTime)
            let endDate = Date(timeIntervalSince1970: bucket.endTime)
            let totalCost = bucket.results.reduce(0.0) { $0 + $1.amount.value }
            guard totalCost > 0 else { continue }

            buckets.append(
                UsageAnalyticsBucket(
                    startDate: startDate,
                    endDate: endDate,
                    model: nil,
                    projectID: fallbackProjectID,
                    costUSD: totalCost,
                    source: .officialAPI,
                    note: "Cost"
                )
            )
        }

        return buckets
            .filter { $0.startDate <= now }
            .sorted {
                if $0.startDate == $1.startDate {
                    return ($0.model ?? $0.note ?? "") < ($1.model ?? $1.note ?? "")
                }
                return $0.startDate > $1.startDate
            }
    }

    private func analyticsStats(from buckets: [UsageAnalyticsBucket], now: Date) -> [QuotaStat] {
        guard !buckets.isEmpty else { return [] }

        let dayStart = utcCalendar.startOfDay(for: now)
        let sevenDayStart = utcCalendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let thirtyDayStart = utcCalendar.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart

        let today = analyticsTotals(from: buckets, since: dayStart)
        let sevenDay = analyticsTotals(from: buckets, since: sevenDayStart)
        let thirtyDay = analyticsTotals(from: buckets, since: thirtyDayStart)

        var stats: [QuotaStat] = [
            QuotaStat(label: "Today Tokens", value: today.tokens, unit: "tok", subtitle: "Official usage API"),
            QuotaStat(label: "7D Tokens", value: sevenDay.tokens, unit: "tok", subtitle: "Official usage API"),
            QuotaStat(label: "30D Tokens", value: thirtyDay.tokens, unit: "tok", subtitle: "Official usage API"),
            QuotaStat(label: "Today Requests", value: today.requests, unit: "req", subtitle: "Official usage API"),
            QuotaStat(label: "7D Requests", value: sevenDay.requests, unit: "req", subtitle: "Official usage API")
        ]

        if thirtyDay.cost > 0 {
            stats.append(QuotaStat(label: "Today Cost", value: today.cost, unit: "$", subtitle: "Official costs API"))
            stats.append(QuotaStat(label: "7D Cost", value: sevenDay.cost, unit: "$", subtitle: "Official costs API"))
            stats.append(QuotaStat(label: "30D Cost", value: thirtyDay.cost, unit: "$", subtitle: "Official costs API"))
        }

        return stats
    }

    private func analyticsEvents(from buckets: [UsageAnalyticsBucket]) -> [UsageEvent] {
        let grouped = Dictionary(grouping: buckets.filter { $0.totalTokens > 0 }, by: { $0.startDate })

        return grouped.map { date, dayBuckets in
            let tokens = dayBuckets.reduce(0) { $0 + $1.totalTokens }
            let model = topModelName(in: dayBuckets)
            return UsageEvent(timestamp: date, tokens: tokens, model: model, type: .bucket)
        }
        .sorted { $0.timestamp > $1.timestamp }
        .prefix(1_000)
        .map { $0 }
    }

    private func analyticsTotals(from buckets: [UsageAnalyticsBucket], since startDate: Date) -> OpenAIAnalyticsTotals {
        var totals = OpenAIAnalyticsTotals()
        for bucket in buckets where bucket.startDate >= startDate {
            totals.tokens += bucket.totalTokens
            totals.requests += bucket.requests
            totals.cost += bucket.costUSD ?? 0
        }
        return totals
    }

    private func topModelName(in buckets: [UsageAnalyticsBucket]) -> String? {
        let totalsByModel = buckets.reduce(into: [String: Double]()) { partial, bucket in
            guard let model = bucket.model else { return }
            partial[model, default: 0] += bucket.totalTokens
        }
        return totalsByModel.max { lhs, rhs in
            if lhs.value == rhs.value { return lhs.key > rhs.key }
            return lhs.value < rhs.value
        }?.key
    }

    private func chooseDisplayRateLimit(
        from rateLimits: [OpenAIRateLimit],
        dailyUsageByModel: [String: OpenAIUsageTotals],
        minuteUsageByModel: [String: OpenAIUsageTotals]
    ) -> OpenAIRateLimit {
        rateLimits.max { lhs, rhs in
            let leftScore = utilizationScore(
                for: lhs,
                dailyUsage: dailyUsageByModel[lhs.model] ?? .zero,
                minuteUsage: minuteUsageByModel[lhs.model] ?? .zero
            )
            let rightScore = utilizationScore(
                for: rhs,
                dailyUsage: dailyUsageByModel[rhs.model] ?? .zero,
                minuteUsage: minuteUsageByModel[rhs.model] ?? .zero
            )

            if leftScore == rightScore {
                let leftActivity = activityScore(
                    dailyUsage: dailyUsageByModel[lhs.model] ?? .zero,
                    minuteUsage: minuteUsageByModel[lhs.model] ?? .zero
                )
                let rightActivity = activityScore(
                    dailyUsage: dailyUsageByModel[rhs.model] ?? .zero,
                    minuteUsage: minuteUsageByModel[rhs.model] ?? .zero
                )

                if leftActivity == rightActivity {
                    return lhs.model < rhs.model
                }

                return leftActivity < rightActivity
            }

            return leftScore < rightScore
        } ?? rateLimits[0]
    }

    private func utilizationScore(
        for rateLimit: OpenAIRateLimit,
        dailyUsage: OpenAIUsageTotals,
        minuteUsage: OpenAIUsageTotals
    ) -> Double {
        var score = 0.0

        if let dailyLimit = rateLimit.maxRequestsPer1Day, dailyLimit > 0 {
            score = max(score, dailyUsage.requests / dailyLimit)
        }

        if rateLimit.maxRequestsPer1Minute > 0 {
            score = max(score, minuteUsage.requests / rateLimit.maxRequestsPer1Minute)
        }

        if rateLimit.maxTokensPer1Minute > 0 {
            score = max(score, minuteUsage.tokens / rateLimit.maxTokensPer1Minute)
        }

        return score
    }

    private func activityScore(
        dailyUsage: OpenAIUsageTotals,
        minuteUsage: OpenAIUsageTotals
    ) -> Double {
        (dailyUsage.requests * 10_000) + (minuteUsage.requests * 100) + minuteUsage.tokens
    }

    private func displayModelName(_ model: String) -> String {
        model
    }

    private func normalizedModelName(_ model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty else {
            return nil
        }
        return model
    }

    private func shortProjectID(_ projectID: String) -> String {
        guard projectID.count > 18 else { return projectID }
        return "\(projectID.prefix(10))…\(projectID.suffix(4))"
    }
}

private struct OpenAIErrorEnvelope: Decodable {
    let error: OpenAIErrorDetail
}

private struct OpenAIErrorDetail: Decodable {
    let message: String
}

private struct OpenAIUsageBucketPage: Decodable {
    let object: String
    let data: [OpenAIUsageBucket]
    let hasMore: Bool
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case hasMore = "has_more"
        case nextPage = "next_page"
    }
}

private struct OpenAIUsageBucket: Decodable {
    let object: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let results: [OpenAICompletionsUsageResult]

    private enum CodingKeys: String, CodingKey {
        case object
        case startTime = "start_time"
        case endTime = "end_time"
        case results
    }
}

private struct OpenAICompletionsUsageResult: Decodable {
    let inputTokens: Double
    let outputTokens: Double
    let inputCachedTokens: Double?
    let inputAudioTokens: Double?
    let outputAudioTokens: Double?
    let numModelRequests: Double
    let model: String?
    let projectID: String?

    var totalTokens: Double {
        inputTokens + outputTokens + (inputAudioTokens ?? 0) + (outputAudioTokens ?? 0)
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case inputCachedTokens = "input_cached_tokens"
        case inputAudioTokens = "input_audio_tokens"
        case outputAudioTokens = "output_audio_tokens"
        case numModelRequests = "num_model_requests"
        case model
        case projectID = "project_id"
    }
}

private struct OpenAIRateLimitListResponse: Decodable {
    let object: String
    let data: [OpenAIRateLimit]
    let firstID: String?
    let lastID: String?
    let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case firstID = "first_id"
        case lastID = "last_id"
        case hasMore = "has_more"
    }
}

private struct OpenAIRateLimit: Decodable {
    let id: String
    let model: String
    let maxRequestsPer1Minute: Double
    let maxTokensPer1Minute: Double
    let maxRequestsPer1Day: Double?
    let maxImagesPer1Minute: Double?
    let maxAudioMegabytesPer1Minute: Double?
    let batch1DayMaxInputTokens: Double?

    private enum CodingKeys: String, CodingKey {
        case id
        case model
        case maxRequestsPer1Minute = "max_requests_per_1_minute"
        case maxTokensPer1Minute = "max_tokens_per_1_minute"
        case maxRequestsPer1Day = "max_requests_per_1_day"
        case maxImagesPer1Minute = "max_images_per_1_minute"
        case maxAudioMegabytesPer1Minute = "max_audio_megabytes_per_1_minute"
        case batch1DayMaxInputTokens = "batch_1_day_max_input_tokens"
    }
}

private struct OpenAIUsageTotals {
    var requests: Double
    var tokens: Double

    static let zero = OpenAIUsageTotals(requests: 0, tokens: 0)
}

private struct OpenAIAnalyticsTotals {
    var tokens: Double = 0
    var requests: Double = 0
    var cost: Double = 0
}

private struct OpenAICostBucketPage: Decodable {
    let object: String?
    let data: [OpenAICostBucket]
    let hasMore: Bool
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case hasMore = "has_more"
        case nextPage = "next_page"
    }
}

private struct OpenAICostBucket: Decodable {
    let object: String?
    let startTime: TimeInterval
    let endTime: TimeInterval
    let results: [OpenAICostResult]

    private enum CodingKeys: String, CodingKey {
        case object
        case startTime = "start_time"
        case endTime = "end_time"
        case results
    }
}

private struct OpenAICostResult: Decodable {
    let amount: OpenAIMoneyAmount
    let projectID: String?
    let lineItem: String?

    private enum CodingKeys: String, CodingKey {
        case amount
        case projectID = "project_id"
        case lineItem = "line_item"
    }
}

private struct OpenAIMoneyAmount: Decodable {
    let value: Double
    let currency: String?
}

