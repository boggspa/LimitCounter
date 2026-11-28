import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Muse Code subscription web metering (dev.meta.ai/usage)

/// A subscription-quota reading scraped from the Meta Model API usage page.
/// Muse Code subscriptions surface "Current usage" and "Weekly limit" percent
/// meters (plus the weekly reset time) that the CLI does not expose yet.
// MARK: - MuseSubscriptionWebReading
public nonisolated struct MuseSubscriptionWebReading: Sendable, Equatable, Codable {
    public let planName: String?
    public let currentUsedPercent: Double?
    /// The rolling current-window reset. The console renders it as a bare
    /// clock time ("Resets at 9:18 PM") because the window is hours long.
    public let currentResetAt: Date?
    public let weeklyUsedPercent: Double?
    public let weeklyResetAt: Date?

    public init(
        planName: String?,
        currentUsedPercent: Double?,
        currentResetAt: Date? = nil,
        weeklyUsedPercent: Double?,
        weeklyResetAt: Date?
    ) {
        self.planName = planName
        self.currentUsedPercent = currentUsedPercent
        self.currentResetAt = currentResetAt
        self.weeklyUsedPercent = weeklyUsedPercent
        self.weeklyResetAt = weeklyResetAt
    }

    /// A reading with no meter is not a successful scrape: the plan name also
    /// appears on upsell chrome for accounts without a subscription.
    public var isEmpty: Bool {
        currentUsedPercent == nil && weeklyUsedPercent == nil
    }
}

/// Scrapes the Meta usage console for the Muse Code subscription meters using
/// the same imported dev.meta.ai session as the billing reader. A plain
/// request is tried first (it can see server-rendered markup and RSC
/// payloads); on macOS a hidden rendered load is the fallback for
/// client-side-only rollouts of the console.
public struct MuseSubscriptionWebClient: Sendable {
    public let baseURL: URL
    public let cookieDomains: [String]

    public init(baseURL: URL, cookieDomains: [String]) {
        self.baseURL = baseURL
        self.cookieDomains = cookieDomains
    }

    public func fetch(
        cookieHeader: String,
        now: Date,
        persistCookieHeader: ((String) async -> Bool)? = nil
    ) async -> MuseSubscriptionWebReading? {
        guard !cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        if let reading = await fetchViaURLSession(
            cookieHeader: cookieHeader,
            now: now,
            persistCookieHeader: persistCookieHeader
        ) {
            return reading
        }

        #if os(macOS)
        return await MuseSubscriptionRenderedPageReader.read(
            url: baseURL,
            cookieHeader: cookieHeader,
            now: now
        )
        #else
        return nil
        #endif
    }

    private func fetchViaURLSession(
        cookieHeader: String,
        now: Date,
        persistCookieHeader: ((String) async -> Bool)?
    ) async -> MuseSubscriptionWebReading? {
        var request = URLRequest(url: baseURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        // Cookie-inert session: the console rotates session cookies via
        // Set-Cookie, and the shared cookie jar would override the imported
        // Keychain header on every fetch after the first.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }

        if let rotatedHeader = ImportedCookieHeaderMerger.mergedHeader(
            existingHeader: cookieHeader,
            response: httpResponse,
            requestURL: baseURL,
            allowedDomains: cookieDomains
        ), rotatedHeader != cookieHeader {
            guard let persistCookieHeader,
                  await persistCookieHeader(rotatedHeader) else {
                print("[MuseSubscriptionWebClient] Rotated cookies were received but could not be persisted")
                return nil
            }
        }

        return Self.parse(html: html, now: now)
    }

    // MARK: Parsing

}

#if os(macOS)
#endif

