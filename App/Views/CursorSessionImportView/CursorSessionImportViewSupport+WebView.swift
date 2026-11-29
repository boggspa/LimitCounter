import SwiftUI
import WebKit


// MARK: - WKWebView

extension WKWebView {
    func allCookies() async throws -> [HTTPCookie] {
        try await withCheckedThrowingContinuation { continuation in
            configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    @MainActor
    func renderedBodyText() async -> String? {
        await withCheckedContinuation { continuation in
            evaluateJavaScript("document.body ? document.body.innerText : ''") { value, error in
                guard error == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: value as? String)
            }
        }
    }
}

