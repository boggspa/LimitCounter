import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - APIUsageReportClient

/// Read-only fetches of the two documented cost endpoints. No cookies, no
/// redirects, bounded pages and bodies; the key goes only to its own host.
struct APIUsageReportClient {
    static let anthropicCostReportURL = URL(string: "https://api.anthropic.com/v1/organizations/cost_report")!
    static let openAICostsURL = URL(string: "https://api.openai.com/v1/organization/costs")!
    static let anthropicVersion = "2023-06-01"
    static let userAgent = "LimitCounter (https://github.com/boggspa/LimitCounter)"
    static let maxPages = 8
    static let maxResponseBytes = 4 * 1024 * 1024
    static let requestTimeout: TimeInterval = 10

    private static let rfc3339: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    static func anthropicRequest(adminKey: String, period: APIUsagePeriod, page: String? = nil) -> URLRequest {
        var components = URLComponents(url: anthropicCostReportURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "starting_at", value: rfc3339.string(from: period.start)),
            URLQueryItem(name: "ending_at", value: rfc3339.string(from: period.end)),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        if let page { items.append(URLQueryItem(name: "page", value: page)) }
        components.queryItems = items
        var request = baseRequest(url: components.url ?? anthropicCostReportURL)
        request.setValue(adminKey, forHTTPHeaderField: "x-api-key")
        request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        return request
    }

    static func openAIRequest(adminKey: String, projectID: String?, period: APIUsagePeriod, page: String? = nil) -> URLRequest {
        var components = URLComponents(url: openAICostsURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "start_time", value: String(Int(period.start.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(period.end.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        if let projectID { items.append(URLQueryItem(name: "project_ids", value: projectID)) }
        if let page { items.append(URLQueryItem(name: "page", value: page)) }
        components.queryItems = items
        var request = baseRequest(url: components.url ?? openAICostsURL)
        request.setValue("Bearer \(adminKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func baseRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    func fetch(
        provider: APIUsageReportProvider,
        adminKey: String,
        projectID: String?,
        period: APIUsagePeriod
    ) async -> Result<APIUsageReading, APIUsageReportFailure> {
        var total = 0.0
        var currency: String?
        var buckets = 0
        var lineItems = 0
        var page: String?
        for _ in 0..<Self.maxPages {
            let request = provider == .anthropic
                ? Self.anthropicRequest(adminKey: adminKey, period: period, page: page)
                : Self.openAIRequest(adminKey: adminKey, projectID: projectID, period: period, page: page)
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: ClaudePrepaidRedirectPolicy())
            } catch {
                return .failure(.network)
            }
            guard let http = response as? HTTPURLResponse else { return .failure(.network) }
            switch http.statusCode {
            case 200..<300: break
            case 401, 403: return .failure(.unauthorized(http.statusCode))
            case 429: return .failure(.rateLimited)
            default: return .failure(.http(http.statusCode))
            }
            guard data.count <= Self.maxResponseBytes else { return .failure(.parse) }
            switch provider {
            case .anthropic:
                guard let parsed = APIUsageCostReportParser.anthropicPage(data) else { return .failure(.parse) }
                total += parsed.cents
                currency = "USD"
                buckets += parsed.bucketCount
                lineItems += parsed.lineItemCount
                page = parsed.nextPage
            case .openai:
                guard let parsed = APIUsageCostReportParser.openAIPage(data) else { return .failure(.parse) }
                if let unit = parsed.currency {
                    if let currency, currency != unit { return .failure(.parse) }
                    currency = unit
                }
                total += parsed.total
                buckets += parsed.bucketCount
                lineItems += parsed.lineItemCount
                page = parsed.nextPage
            }
            if page == nil { break }
        }
        let amount = provider == .anthropic ? (total / 100).rounded(toPlaces: 2) : total.rounded(toPlaces: 2)
        return .success(APIUsageReading(total: amount, currency: currency ?? "USD",
                                        bucketCount: buckets, lineItemCount: lineItems))
    }
}

