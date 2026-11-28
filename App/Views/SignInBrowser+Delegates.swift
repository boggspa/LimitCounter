import Combine
import SwiftUI
import WebKit



// MARK: - SignInBrowser

/// The embedded browser behind every web-session importer.
///
/// "Continue with Google" and its kin either redirect the page or open a popup
/// that hands the sign-in back through `window.opener`, so a popup has to be a
/// real WebKit child of the page that opened it. Each one is shown as a nested
/// window over that page, at the size the page asked for, and goes away when
/// the page calls `window.close()`. Loading a popup's URL into the importer
/// instead cut `window.opener`, so the sign-in never reached the page waiting
/// for it.
@MainActor
final class SignInBrowser: NSObject, ObservableObject {
    let webView: WKWebView

    /// Open popups, oldest first; the last is frontmost.
    @Published private(set) var popups: [SignInPopup] = []

    /// `dataStore` is the cookie jar the sign-in lands in, `nil` for WebKit's
    /// default. With one store for everything, a provider's second account
    /// signed in over its first: the importer showed whoever signed in last,
    /// and signing out there to switch ended the other account's session on
    /// the server.
    init(dataStore: WKWebsiteDataStore? = nil) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore ?? .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    /// Closes a popup the way its own `window.close()` would, so a page polling
    /// `popup.closed` stops waiting for a sign-in that is not coming.
    func close(_ popup: SignInPopup) {
        popup.webView.evaluateJavaScript("window.close()")
        remove(popup.webView)
    }

    /// Drops this store's cookies and site data for `domains`, then loads
    /// `startURL` so the site asks for a sign-in again. Nothing is sent to the
    /// site: its own "Log out" ends the session on the server, and with it the
    /// copy of that session an account already imported.
    func forgetSignIn(forDomains domains: [String], thenLoad startURL: URL) async {
        let store = webView.configuration.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types).filter {
            SignInSiteData.belongs($0.displayName, to: domains)
        }
        if !records.isEmpty {
            await store.removeData(ofTypes: types, for: records)
        }
        for popup in popups {
            close(popup)
        }
        webView.load(URLRequest(url: startURL))
    }

    private func remove(_ webView: WKWebView) {
        popups.removeAll { $0.webView === webView }
    }
}


// MARK: - SignInBrowser

extension SignInBrowser: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Built from the configuration WebKit passes in: that is what keeps
        // `window.opener` and the importer's cookie store.
        let popupView = WKWebView(frame: .zero, configuration: configuration)
        popupView.uiDelegate = self
        popupView.navigationDelegate = self
        popupView.allowsBackForwardNavigationGestures = true
        popups.append(SignInPopup(
            webView: popupView,
            requestedSize: SignInPopupLayout.requestedSize(
                width: windowFeatures.width,
                height: windowFeatures.height
            )
        ))
        return popupView
    }

    func webViewDidClose(_ webView: WKWebView) {
        remove(webView)
    }
}

