import Combine
import SwiftUI
import WebKit




// MARK: - SignInBrowserView

/// The importer's page, with any popups it opened floating over it.
struct SignInBrowserView: View {
    @ObservedObject var browser: SignInBrowser

    var body: some View {
        SignInWebView(webView: browser.webView)
            .overlay {
                if !browser.popups.isEmpty {
                    GeometryReader { proxy in
                        ZStack(alignment: .topLeading) {
                            // The page is waiting on its popup, so it dims and
                            // stops taking clicks, like a window behind a sheet.
                            Color.black.opacity(0.3)
                            ForEach(Array(browser.popups.enumerated()), id: \.element.id) { depth, popup in
                                let frame = SignInPopupLayout.frame(
                                    requested: popup.requestedSize,
                                    depth: depth,
                                    in: proxy.size
                                )
                                SignInPopupWindow(popup: popup) { browser.close(popup) }
                                    .frame(width: frame.width, height: frame.height)
                                    .offset(x: frame.minX, y: frame.minY)
                            }
                        }
                    }
                }
            }
    }
}

