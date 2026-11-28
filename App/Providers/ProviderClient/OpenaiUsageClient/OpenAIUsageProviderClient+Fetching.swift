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
    func fetchRateLimits(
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
    func fetchCompletionsUsage(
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
    func fetchAllCompletionsUsageBuckets(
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
    func fetchCosts(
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
    func fetchAllCostBuckets(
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
}
