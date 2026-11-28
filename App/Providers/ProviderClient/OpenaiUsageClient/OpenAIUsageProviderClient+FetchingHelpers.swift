import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OpenAIUsageProviderClient (extension)

extension OpenAIUsageProviderClient {

    func fetchAnalyticsBuckets(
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
    func fetchData(from url: URL, bearerToken: String) async throws -> Data {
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
    func resolvedBaseURL(customEndpoint: String?) throws -> URL {
        let rawValue = customEndpoint ?? "https://api.openai.com/v1"
        guard var url = URL(string: rawValue) else {
            throw ProviderFetchError.parsingError("Custom OpenAI endpoint is not a valid URL.")
        }
        if url.path.isEmpty || url.path == "/" {
            url.appendPathComponent("v1")
        }
        return url
    }
    func makeURL(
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
}
