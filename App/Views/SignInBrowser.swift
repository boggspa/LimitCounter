import Combine
import SwiftUI
import WebKit



extension SignInBrowser: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        // The committed page, not `webView.url`: partway through a server
        // redirect that already names the redirect's target.
        let leaving = webView.backForwardList.currentItem?.url
        guard navigationAction.targetFrame?.isMainFrame == true,
              (navigationAction.request.httpMethod ?? "GET") == "GET",
              let url = navigationAction.request.url,
              let chooserURL = SignInAccountChooser.url(forcingChoiceIn: url, leaving: leaving) else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        // Re-issued by the page, not with `load(_:)`: an app-initiated load
        // takes a popup out of its opener's browsing context, and the opener
        // then sees it as closed and never gets the sign-in back.
        webView.callAsyncJavaScript(
            "location.assign(url)",
            arguments: ["url": chooserURL.absoluteString],
            in: nil,
            in: .defaultClient
        ) { result in
            // A page that cannot navigate itself would leave the sign-in
            // stalled; the chooser without `window.opener` beats nothing.
            if case .failure = result {
                webView.load(URLRequest(url: chooserURL))
            }
        }
    }
}






/// One popup drawn as a small window: a title bar naming the site it is on,
/// and a close button for flows that never close themselves.
struct SignInPopupWindow: View {
    @ObservedObject var popup: SignInPopup
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: popup.isSecure ? "lock.fill" : "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(popup.host ?? "Opening…")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Close this window")
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 10)
            .frame(height: SignInPopupLayout.titleBarHeight)
            .background(.bar)

            Divider()

            SignInWebView(webView: popup.webView)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15))
        }
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
    }
}

#if os(iOS)
struct SignInWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
struct SignInWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif
