import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Ollama Cloud Provider Client


public struct OllamaProviderClient: ProviderClient {
    public let providerID: ProviderID = .ollama

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let credentials, !credentials.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let rawCookie = credentials.normalizedAccessToken
            ?? credentials.extraFields?["ollamaCookie"]
            ?? credentials.accountIdentifier

        guard let rawCookie = rawCookie?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCookie.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let sessionCookie = normalizeCookie(rawCookie)
        let customURLString = credentials.customEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointURL = (customURLString?.isEmpty == false ? URL(string: customURLString!) : nil)
            ?? URL(string: "https://ollama.com/settings")!

        var request = URLRequest(url: endpointURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: NSError(domain: "OllamaProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response from ollama.com"]))
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 || httpResponse.url?.path.contains("/login") == true {
            throw ProviderFetchError.credentialExpired("Ollama session cookie expired or invalid. Please update in settings.")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw ProviderFetchError.parsingError("HTTP \(httpResponse.statusCode) from ollama.com")
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw ProviderFetchError.parsingError("Unable to decode Ollama response HTML")
        }

        return try parseOllamaSettingsHTML(html, fetchedAt: Date())
    }

    struct ExtractedMetric {
        let percent: Double
        let resetDate: Date?
        let resetDescription: String?
    }

    /// A dollar-denominated monthly meter ("$0 of $60 used") shown on newer
    /// paid Ollama settings pages in place of the legacy percent meters.
    struct ExtractedDollarMetric {
        let used: Double
        let total: Double
        let resetDate: Date?
        let resetDescription: String?
    }

    struct WeeklyLimitBanner {
        let resumeDate: Date?
    }

}

