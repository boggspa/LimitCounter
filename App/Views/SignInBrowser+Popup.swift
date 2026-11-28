import Combine
import SwiftUI
import WebKit




// MARK: - SignInPopup

/// A popup a sign-in page opened, and the site it is showing.
@MainActor
final class SignInPopup: ObservableObject, Identifiable {
    let webView: WKWebView
    /// The content size the page asked `window.open` for, if it asked.
    let requestedSize: CGSize?

    /// Shown in the popup's title bar, so a sign-in page reads plainly as
    /// accounts.google.com or github.com rather than as part of the importer.
    @Published private(set) var host: String?
    @Published private(set) var isSecure = true

    private var urlObservation: NSKeyValueObservation?

    init(webView: WKWebView, requestedSize: CGSize?) {
        self.webView = webView
        self.requestedSize = requestedSize
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.show(webView.url)
            }
        }
    }

    private func show(_ url: URL?) {
        // A popup starts on about:blank; keep the last real site meanwhile.
        guard let url, let host = url.host, !host.isEmpty else { return }
        self.host = host
        isSecure = url.scheme == "https"
    }
}

