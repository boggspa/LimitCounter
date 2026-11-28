import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - TokenPlanWebClient

/// Fetches and renders a token-plan console page with the imported browser
/// session, then parses the visible quota meter. Qwen and MiMo are client-side
/// applications: a plain URLSession request only receives their JavaScript
/// shell and cannot see the values shown in the browser.
/// The rendered path also preserves WebKit local-storage authentication.
public struct TokenPlanWebClient: Sendable {
    public let baseURL: URL
    public let resetDatePolicy: TokenPlanResetDatePolicy

    public init(
        baseURL: URL,
        resetDatePolicy: TokenPlanResetDatePolicy = .planEndFallback
    ) {
        self.baseURL = baseURL
        self.resetDatePolicy = resetDatePolicy
    }

    public func fetch(cookieHeader: String) async -> TokenPlanWebReading? {
        guard !cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        #if os(macOS)
        return await TokenPlanRenderedPageReader.read(
            url: baseURL,
            cookieHeader: cookieHeader,
            resetDatePolicy: resetDatePolicy
        )
        #else
        var request = URLRequest(url: baseURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        // Cookie-inert session: console pages rotate session cookies via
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

        return Self.parse(html: html, resetDatePolicy: resetDatePolicy)
        #endif
    }

    // MARK: Parsing



    static func parseQwen(renderedText: String) -> TokenPlanWebReading? {
        return parse(
            renderedText: MistralWebSubscriptionClient.normalizedRenderedText(from: renderedText),
            payloadText: "",
            resetDatePolicy: .usageResetOnly
        )
    }














}

