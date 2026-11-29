import SwiftUI
import WebKit


// MARK: - CursorSessionImportModel

@MainActor
final class CursorSessionImportModel {
    let browser = SignInBrowser()
    var webView: WKWebView { browser.webView }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        webView.load(URLRequest(url: startURL))
    }

    func captureCookieHeader() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "cursor.com"
                || domain.hasSuffix(".cursor.com")
                || domain == "cursor.sh"
                || domain.hasSuffix(".cursor.sh")
        }

        guard !relevantCookies.isEmpty else {
            throw CursorSessionImportError.noCookiesFound
        }

        let header = relevantCookies
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CursorSessionImportError.noCookiesFound
        }

        return header
    }

    static func clearStoredWebsiteData() {
        let store = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: dataTypes) { records in
            let cursorRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return name == "cursor.com"
                    || name.hasSuffix(".cursor.com")
                    || name == "cursor.sh"
                    || name.hasSuffix(".cursor.sh")
                    || name.contains("cursor")
            }
            guard !cursorRecords.isEmpty else { return }
            store.removeData(ofTypes: dataTypes, for: cursorRecords) {}
        }
    }
}

