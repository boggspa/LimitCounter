import SwiftUI
import WebKit


// MARK: - QwenWebSessionImportModel

@MainActor
final class QwenWebSessionImportModel {
    let browser = SignInBrowser()
    var webView: WKWebView { browser.webView }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        let savedURL = KeychainService.shared.credential(for: .qwen)?.extraFields?[SpendProviderCredentialField.browserSessionURL]
        webView.load(URLRequest(url: BrowserSessionRefreshPolicy.validatedURL(savedURL, fallback: startURL)))
      }

    func captureSession() async throws -> (cookieHeader: String, reading: TokenPlanWebReading) {
        let cookieHeader = try await captureCookieHeader()
        guard let renderedText = await webView.renderedBodyText(),
              let reading = TokenPlanWebClient.parseQwen(renderedText: renderedText),
              reading.quotaUsedPercent != nil else {
            throw QwenWebSessionImportError.noQuotaReading
        }
        return (cookieHeader, reading)
    }

    func captureCookieHeader() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "alibabacloud.com" || domain.hasSuffix(".alibabacloud.com")
                  || domain == "aliyun.com" || domain.hasSuffix(".aliyun.com")
          }

        guard !relevantCookies.isEmpty else {
            throw QwenWebSessionImportError.noCookiesFound
          }

        let header = relevantCookies
              .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
              .map { "\($0.name)=\($0.value)" }
              .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QwenWebSessionImportError.noCookiesFound
          }

        return header
      }

    static func clearStoredWebsiteData() {
        let store = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: dataTypes) { records in
            let qwenRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return name == "alibabacloud.com" || name.hasSuffix(".alibabacloud.com")
                      || name == "aliyun.com" || name.hasSuffix(".aliyun.com")
              }
            guard !qwenRecords.isEmpty else { return }
            store.removeData(ofTypes: dataTypes, for: qwenRecords) {}
          }
      }
}

