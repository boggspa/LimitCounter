import SwiftUI
import WebKit


// MARK: - CerebrasWebSessionImportModel

@MainActor
final class CerebrasWebSessionImportModel {
    let browser = SignInBrowser()
    var webView: WKWebView { browser.webView }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        let savedURL = KeychainService.shared.credential(for: .cerebras)?.extraFields?[SpendProviderCredentialField.browserSessionURL]
        webView.load(URLRequest(url: BrowserSessionRefreshPolicy.validatedURL(savedURL, fallback: startURL)))
     }

    func captureSession() async throws -> (cookieHeader: String, reading: WebBillingReading) {
        let cookieHeader = try await captureCookieHeader()
        guard let renderedText = await webView.renderedBodyText(),
              let reading = WebBillingClient.parse(html: renderedText, now: Date()) else {
            throw CerebrasWebSessionImportError.noBillingReading
        }
        return (cookieHeader, reading)
    }

    private func captureCookieHeader() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "cerebras.ai" || domain.hasSuffix(".cerebras.ai")
         }

        guard !relevantCookies.isEmpty else {
            throw CerebrasWebSessionImportError.noCookiesFound
         }

        let header = relevantCookies
             .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
             .map { "\($0.name)=\($0.value)" }
             .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CerebrasWebSessionImportError.noCookiesFound
         }

        return header
     }

    static func clearStoredWebsiteData() {
        let store = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: dataTypes) { records in
            let cerebrasRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return name == "cerebras.ai" || name.hasSuffix(".cerebras.ai")
             }
            guard !cerebrasRecords.isEmpty else { return }
            store.removeData(ofTypes: dataTypes, for: cerebrasRecords) {}
         }
     }
}


// MARK: - CerebrasWebSessionImportError

enum CerebrasWebSessionImportError: LocalizedError {
    case noCookiesFound
    case noBillingReading

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No Cerebras session cookies were found. Make sure you signed in to cloud.cerebras.ai in the embedded browser first."
        case .noBillingReading:
            return "The Cerebras billing page is signed in, but its current balance has not finished loading. Wait for the balance, then import again."
          }
      }
}


// MARK: - cerebrasWebSessionExtraFields

func cerebrasWebSessionExtraFields(
    cookieHeader: String,
    reading: WebBillingReading,
    url: URL?
) -> [String: String] {
    var fields = browserSessionImportFields(url: url)
    fields[SpendProviderCredentialField.cerebrasCookieHeader] = cookieHeader
    fields[SpendProviderCredentialField.cerebrasCachedAt] = ISO8601DateFormatter().string(from: Date())
    if let balance = reading.balance {
        fields[SpendProviderCredentialField.cerebrasCachedBalance] = String(balance)
    }
    if let spend = reading.spend {
        fields[SpendProviderCredentialField.cerebrasCachedSpend] = String(spend)
    }
    fields[SpendProviderCredentialField.cerebrasCachedCurrency] = reading.currency
    if let periodEnd = reading.periodEnd {
        fields[SpendProviderCredentialField.cerebrasCachedResetAt] = ISO8601DateFormatter().string(from: periodEnd)
    }
    return fields
}

