import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Persistent imported browser sessions

nonisolated struct BrowserMeterResult<Value: Codable & Sendable>: Sendable {
    let value: Value?
    let fetchedAt: Date?
    let failure: String?
    /// Whether `failure` was a rejected credential rather than a page that
    /// loaded but did not parse. The store persists failures as text, so the
    /// kind has to travel with it or every session problem gets reported as a
    /// parse error.
    let failureIsCredential: Bool

    var sourceDescription: String {
        guard let fetchedAt else { return failure ?? "Browser reading unavailable" }
        let stamp = ISO8601DateFormatter().string(from: fetchedAt)
        return failure.map { "Last browser reading \(stamp). \($0)" } ?? "Browser reading \(stamp)"
    }

    /// The stored failure, re-thrown as the kind of error it actually was.
    /// A rejected session has to reach the user as a credential problem so the
    /// card asks them to reconnect; labelling it a parse error implies the page
    /// layout changed and there is nothing to do but wait.
    var failureError: ProviderFetchError? {
        guard let failure else { return nil }
        if failureIsCredential { return ProviderFetchError.credentialExpired(failure) }
        // `failure` holds a localized description, so a parsing error already
        // carries the prefix and wrapping it again would read
        // "Parse error: Parse error: …".
        let prefix = "Parse error: "
        return ProviderFetchError.parsingError(
            failure.hasPrefix(prefix) ? String(failure.dropFirst(prefix.count)) : failure
        )
    }
}

/// Which WebKit store holds an account's browser sign-in.
///
/// A primary account keeps WebKit's default store, where every sign-in made
/// before accounts existed already lives. A secondary account of a provider
/// listed here signs in to a store of its own, so importing it cannot sign the
/// primary out — on Mistral, signing out to switch accounts ended the other
/// account's session on the server. Providers whose background readers render
/// the dashboard with the default store stay off the list until those readers
/// take the account's store too, or a second account would read the first.
enum ProviderWebSessionStore {
    static let providersWithAccountStores: Set<ProviderID> = [.mistral, .kimi]

    /// Stable across launches, derived from the account key; `nil` means
    /// WebKit's default store.
    static func identifier(for account: ProviderAccountKey) -> UUID? {
        guard !account.isPrimary, providersWithAccountStores.contains(account.providerID) else {
            return nil
        }
        let digest = SHA256.hash(data: Data("LimitCounter.webSessionStore.v1|\(account.rawValue)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // name-based version
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

nonisolated enum BrowserSessionRefreshPolicy {
    static func allowsNavigation(to url: URL, dashboardHost: String) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        if host == dashboardHost { return true }
        // The console obtains a short-lived ticket through Alibaba's own
        // account service even when its Google/GitHub SSO is still valid.
        if dashboardHost == "modelstudio.console.alibabacloud.com" {
            return ["alibabacloud.com", "aliyun.com"].contains {
                host == $0 || host.hasSuffix("." + $0)
            }
        }
        return false
    }

    static func validatedURL(_ value: String?, fallback: URL) -> URL {
        guard let value, let url = URL(string: value),
              url.scheme == "https", url.host == fallback.host,
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return fallback }
        return url
    }

    static func cacheKey(url: URL, sessionID: String) -> String {
        let digest = SHA256.hash(data: Data("\(url.absoluteString)|\(sessionID)".utf8))
        return "browserMeter.v1." + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func shouldSeedCookies(existing: [HTTPCookie], host: String, now: Date = Date()) -> Bool {
        !existing.contains {
            let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return (host == domain || host.hasSuffix("." + domain))
                && ($0.expiresDate.map { $0 > now } ?? true)
        }
    }
}

/// Caches parsed readings, never browser HTML or cookies. The in-flight task
/// belongs to the store so overlapping refreshes share one browser navigation.
@MainActor
final class BrowserMeterRefreshStore {
    static let shared = BrowserMeterRefreshStore()
    private nonisolated struct Entry: Codable, Sendable {
        var value: Data?
        var fetchedAt: Date?
        var nextAttemptAt: Date
        var failure: String?
        /// Optional so entries cached before the kind was recorded still decode.
        var failureIsCredential: Bool?
    }
    private let defaults: UserDefaults
    private var inFlight: [String: Task<Entry, Never>] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: "group.com.chrisizatt.LLMUsageCounter") ?? .standard
    }

    func read<Value: Codable & Sendable>(
        url: URL,
        sessionID: String,
        initial: Value?,
        initialAt: Date?,
        interval: TimeInterval,
        failureInterval: TimeInterval,
        now: Date = Date(),
        fetch: @escaping @MainActor () async throws -> Value
    ) async -> BrowserMeterResult<Value> {
        let key = BrowserSessionRefreshPolicy.cacheKey(url: url, sessionID: sessionID)
        func result(_ entry: Entry) -> BrowserMeterResult<Value> {
            BrowserMeterResult(
                value: entry.value.flatMap { try? JSONDecoder().decode(Value.self, from: $0) },
                fetchedAt: entry.fetchedAt,
                failure: entry.failure,
                failureIsCredential: entry.failureIsCredential ?? false
            )
        }
        if let task = inFlight[key] { return result(await task.value) }
        var entry = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
            ?? Entry(value: nil, fetchedAt: nil, nextAttemptAt: .distantPast, failure: nil, failureIsCredential: nil)
        if let initial, let initialAt, initialAt > (entry.fetchedAt ?? .distantPast) {
            entry.value = try? JSONEncoder().encode(initial)
            entry.fetchedAt = initialAt
            entry.nextAttemptAt = max(entry.nextAttemptAt, initialAt.addingTimeInterval(interval))
        }
        if now < entry.nextAttemptAt { return result(entry) }

        entry.nextAttemptAt = now.addingTimeInterval(failureInterval)
        defaults.set(try? JSONEncoder().encode(entry), forKey: key)
        let previous = entry
        let task = Task { @MainActor in
            var next = previous
            do {
                let value = try await fetch()
                next.value = try JSONEncoder().encode(value)
                next.fetchedAt = now
                next.nextAttemptAt = now.addingTimeInterval(interval)
                next.failure = nil
                next.failureIsCredential = nil
            } catch {
                next.failure = error.localizedDescription
                next.failureIsCredential = (error as? ProviderFetchError)?.isCredentialFailure ?? false
            }
            defaults.set(try? JSONEncoder().encode(next), forKey: key)
            return next
        }
        inFlight[key] = task
        let completed = await task.value
        inFlight[key] = nil
        return result(completed)
    }
}

#if os(macOS)
/// Renders with the importer's WebKit store. Its current cookies and local
/// storage are authoritative; an old imported Cookie header must not replace them.
@MainActor
final class ImportedSessionPageReader: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private let panel: NSPanel
    private var continuation: CheckedContinuation<String, Error>?
    private var polling: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private let host: String
    private let isReady: (String) -> Bool

    private init(url: URL, isReady: @escaping (String) -> Bool) {
        host = url.host ?? ""
        self.isReady = isReady
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), configuration: configuration)
        panel = NSPanel(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1100, height: 800),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        super.init()
        webView.navigationDelegate = self
        panel.contentView = webView
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.01
    }

    static func read(url: URL, cookieHeader: String, isReady: @escaping (String) -> Bool) async throws -> String {
        let reader = ImportedSessionPageReader(url: url, isReady: isReady)
        try await reader.seedMissingSession(cookieHeader)
        try Task.checkCancellation()
        return try await reader.load(url)
    }

    private func seedMissingSession(_ header: String) async throws {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let cookies = await store.allCookies()
        guard BrowserSessionRefreshPolicy.shouldSeedCookies(existing: cookies, host: host) else { return }
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[0].isEmpty,
                  let cookie = HTTPCookie(properties: [
                    .name: pair[0], .value: pair[1], .domain: host, .path: "/", .secure: "TRUE"
                  ]) else { continue }
            await store.setCookie(cookie)
        }
    }

    private func load(_ url: URL) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                guard !Task.isCancelled else {
                    finish(.failure(CancellationError()))
                    return
                }
                panel.orderFrontRegardless()
                deadline = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(18))
                    guard !Task.isCancelled else { return }
                    self?.finish(.failure(ProviderFetchError.parsingError("Browser meters did not load. Open the provider's session import to check its sign-in.")))
                }
                webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18))
                polling = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        guard let self else { return }
                        if self.webView.url?.host == self.host,
                           let value = try? await self.webView.evaluateJavaScript("document.body ? document.body.innerText.slice(0, 250000) : ''"),
                           let text = value as? String {
                            if text.localizedCaseInsensitiveContains("temporarily blocked") {
                                self.finish(.failure(ProviderFetchError.rateLimited))
                                return
                            }
                            if self.isReady(text) {
                                self.finish(.success(text))
                                return
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == true, let url = action.request.url,
           !BrowserSessionRefreshPolicy.allowsNavigation(to: url, dashboardHost: host) {
            decisionHandler(.cancel)
            finish(.failure(ProviderFetchError.credentialExpired("Browser sign-in expired. Open the session import to reconnect.")))
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(ProviderFetchError.parsingError("Browser session process ended; retry after the refresh cooldown.")))
    }
    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        polling?.cancel()
        deadline?.cancel()
        polling = nil
        deadline = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        panel.orderOut(nil)
        panel.contentView = nil
        continuation.resume(with: result)
    }
}
#endif

