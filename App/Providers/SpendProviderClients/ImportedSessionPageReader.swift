import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


#if os(macOS)
// MARK: - ImportedSessionPageReader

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
