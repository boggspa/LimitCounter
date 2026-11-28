import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Mistral Web Subscription Client

public nonisolated struct MistralWebSubscriptionResult: Sendable, Codable, Equatable {
    public let planName: String?
    public let apiSpent: Double?
    public let apiAllowance: Double?
    public let vibeSpent: Double?
    public let vibeAllowance: Double?
    public let currency: String
    public let periodEnd: Date?

    public init(
        planName: String?,
        apiSpent: Double?,
        apiAllowance: Double?,
        vibeSpent: Double?,
        vibeAllowance: Double?,
        currency: String,
        periodEnd: Date?
    ) {
        self.planName = planName
        self.apiSpent = apiSpent
        self.apiAllowance = apiAllowance
        self.vibeSpent = vibeSpent
        self.vibeAllowance = vibeAllowance
        self.currency = currency
        self.periodEnd = periodEnd
    }
}




/// What one read of admin.mistral.ai/subscription found.
public nonisolated enum MistralWebSubscriptionOutcome: Sendable, Equatable {
    case reading(MistralWebSubscriptionResult)
    /// The page wanted a sign-in: the imported session ended or was revoked,
    /// and only a fresh import brings it back.
    case signedOut
    /// Anything else that left no reading — a network failure, an error
    /// status, a page the parser does not recognise, or rotated cookies the
    /// keychain would not take. Worth retrying; not the user's to fix.
    case unreadable(String)

    public var reading: MistralWebSubscriptionResult? {
        if case .reading(let reading) = self { return reading }
        return nil
    }
}

public struct MistralWebSubscriptionClient: Sendable {
    static let subscriptionURL = URL(string: "https://admin.mistral.ai/subscription")!

    private let makeSession: @Sendable () -> URLSession

    public init() {
        self.init(makeSession: { URLSession(configuration: Self.cookieInertConfiguration()) })
    }

    init(makeSession: @escaping @Sendable () -> URLSession) {
        self.makeSession = makeSession
    }

    /// admin.mistral.ai rotates session cookies via Set-Cookie, and a shared
    /// cookie jar would override the imported Keychain header on every fetch
    /// after the first.
    nonisolated static func cookieInertConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        return configuration
    }

    public func fetch(
        cookieHeader: String,
        now: Date,
        persistCookieHeader: ((String) async -> Bool)? = nil
    ) async -> MistralWebSubscriptionOutcome {
        let url = Self.subscriptionURL
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let httpResponse: HTTPURLResponse
        do {
            let (body, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                return .unreadable("admin.mistral.ai sent no HTTP response")
            }
            data = body
            httpResponse = response
        } catch {
            return .unreadable(error.localizedDescription)
        }

        if [401, 403].contains(httpResponse.statusCode) || Self.isSignInRedirect(httpResponse.url) {
            return .signedOut
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            return .unreadable("admin.mistral.ai answered HTTP \(httpResponse.statusCode)")
        }
        guard let html = String(data: data, encoding: .utf8) else {
            return .unreadable("admin.mistral.ai sent a page that is not UTF-8 text")
        }
        if Self.isSignInPage(html: html) {
            return .signedOut
        }

        if let rotatedHeader = ImportedCookieHeaderMerger.mergedHeader(
            existingHeader: cookieHeader,
            response: httpResponse,
            requestURL: url,
            allowedDomains: ["mistral.ai"]
        ), rotatedHeader != cookieHeader {
            guard let persistCookieHeader,
                  await persistCookieHeader(rotatedHeader) else {
                print("[MistralWebSubscriptionClient] Rotated cookies were received but could not be persisted")
                return .unreadable("Mistral rotated this session, and the new cookies could not be saved to Keychain")
            }
        }

        guard let reading = Self.parse(html: html, now: now) else {
            return .unreadable("The subscription page had no usage meters Limit Counter recognises")
        }
        return .reading(reading)
    }

    // MARK: Parsing

    public static func parse(html: String, now: Date) -> MistralWebSubscriptionResult? {
        let renderedText = normalizedRenderedText(from: html)
        if isSignInPage(renderedText: renderedText) {
            return nil
        }

        let payloadText = normalizedScriptPayloadText(from: html)

        let apiReading = meterReading(labeled: "API usage", in: renderedText, now: now)
            ?? meterReading(labeled: "API usage", in: payloadText, now: now)
        let vibeReading = vibeMeterReading(in: renderedText, now: now)
            ?? vibeMeterReading(in: payloadText, now: now)

        guard apiReading != nil || vibeReading != nil else { return nil }

        return MistralWebSubscriptionResult(
            planName: planName(in: renderedText) ?? planName(in: payloadText),
            apiSpent: apiReading?.spent,
            apiAllowance: apiReading?.allowance,
            vibeSpent: vibeReading?.spent,
            vibeAllowance: vibeReading?.allowance,
            currency: apiReading?.currency ?? vibeReading?.currency ?? fallbackCurrency(in: renderedText),
            periodEnd: vibeReading?.resetDate ?? apiReading?.resetDate
        )
    }

    /// Returns the first occurrence of `label` that is followed by at least one
    /// currency amount before the next section landmark. Iterating occurrences
    /// keeps duplicated strings in navigation or embedded payloads harmless.
    /// The Vibe meter under whichever heading the page uses. Every Vibe
    /// heading is exempt from ending the block, so a description that repeats
    /// the meter's name ("allowance for Vibe & Studio") cannot clip its amounts.
}

