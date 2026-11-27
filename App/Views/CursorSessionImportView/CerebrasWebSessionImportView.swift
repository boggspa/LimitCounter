import SwiftUI
import WebKit

// MARK: - Cerebras Web Session Import View

struct CerebrasWebSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model = CerebrasWebSessionImportModel()
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    /// The user's Cerebras billing page. The org id is preserved so the
     /// embedded browser lands on the right billing context.
    private let startURL = URL(string: "https://cloud.cerebras.ai/platform/billing")!

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            SignInBrowserView(browser: model.browser)
                 .frame(minWidth: 720, minHeight: 560)

            Divider()

            footer
         }
         .frame(minWidth: 760, minHeight: 720)
         .onAppear {
            model.load(startURL: startURL)
         }
         .alert("Could Not Import Session", isPresented: $showImportError) {
            Button("OK", role: .cancel) {}
         } message: {
            Text(importError ?? "No Cerebras session cookies were found in the embedded browser.")
         }
     }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProviderBrandIconView(providerID: .cerebras, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cerebras web session")
                         .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, then import the active cloud.cerebras.ai session into Keychain.")
                         .font(.subheadline)
                         .foregroundStyle(.secondary)
                 }

                Spacer()
             }
             .padding(.horizontal, 20)
             .padding(.top, 18)

            Text("We only capture cookies from this embedded Cerebras session. The session is saved to macOS Keychain to read your Cerebras current balance and billing-period spend from cloud.cerebras.ai/billing.")
                 .font(.footnote)
                 .foregroundStyle(.secondary)
                 .padding(.horizontal, 20)
         }
         .padding(.bottom, 14)
     }

    private var footer: some View {
        HStack {
            Text("After signing in, click Import Session to securely save the session cookie in Keychain.")
                 .font(.footnote)
                 .foregroundStyle(.secondary)

            Spacer()

            Button("Cancel") {
                close()
             }
             .buttonStyle(.bordered)

            Button {
                Task {
                    await importCurrentSession()
                 }
             } label: {
                if isImporting {
                    ProgressView()
                         .progressViewStyle(.circular)
                 } else {
                    Text("Import Session")
                 }
             }
             .buttonStyle(.borderedProminent)
             .tint(Color(hex: ProviderID.cerebras.accentColorHex))
             .disabled(isImporting)
         }
         .padding(20)
     }

    private func importCurrentSession() async {
        isImporting = true
        defer { isImporting = false }

        do {
            let session = try await model.captureSession()
            let imported = CredentialImportService.ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: nil,
extraFields: cerebrasWebSessionExtraFields(
                    cookieHeader: session.cookieHeader,
                    reading: session.reading,
                    url: model.webView.url
                ),
                bookmarkData: nil
             )
            onImport(.success(imported))
            close()
         } catch {
            importError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showImportError = true
         }
     }
}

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

private enum CerebrasWebSessionImportError: LocalizedError {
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

private func cerebrasWebSessionExtraFields(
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

func tokenPlanImportExtraFields(
    cookieField: String,
    cookieHeader: String,
    reading: TokenPlanWebReading,
    url: URL?
) -> [String: String] {
    var fields = browserSessionImportFields(url: url).merging([
        cookieField: cookieHeader,
        SpendProviderCredentialField.tokenPlanCachedAt: ISO8601DateFormatter().string(from: Date())
    ], uniquingKeysWith: { _, new in new })
    if let usedPercent = reading.quotaUsedPercent {
        fields[SpendProviderCredentialField.tokenPlanCachedUsedPercent] = String(usedPercent)
    }
    if let planName = reading.planName?.trimmingCharacters(in: .whitespacesAndNewlines),
       !planName.isEmpty {
        fields[SpendProviderCredentialField.tokenPlanCachedPlanName] = planName
    }
    if let periodEnd = reading.periodEnd {
        fields[SpendProviderCredentialField.tokenPlanCachedResetAt] = ISO8601DateFormatter().string(from: periodEnd)
    }
    if let meterPeriod = reading.meterPeriod {
        fields[SpendProviderCredentialField.tokenPlanCachedMeterPeriod] = meterPeriod.rawValue
    }
    return fields
}

func browserSessionImportFields(url: URL?) -> [String: String] {
    var fields = [SpendProviderCredentialField.browserSessionID: UUID().uuidString]
    if let url, url.scheme == "https" {
        fields[SpendProviderCredentialField.browserSessionURL] = url.absoluteString
    }
    return fields
}

