import SwiftUI
import WebKit

// MARK: - Xiaomi MiMo Web Session Import View

struct MimoWebSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model = MimoWebSessionImportModel()
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    private let startURL = URL(string: "https://platform.xiaomimimo.com/console/plan-manage")!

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
            Text(importError ?? "No MiMo session cookies were found in the embedded browser.")
          }
      }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProviderBrandIconView(providerID: .mimo, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Xiaomi MiMo web session")
                          .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, then import the active platform.xiaomimimo.com session into Keychain.")
                          .font(.subheadline)
                          .foregroundStyle(.secondary)
                  }

                Spacer()
              }
              .padding(.horizontal, 20)
              .padding(.top, 18)

            Text("We only capture cookies from this embedded MiMo session. The session is saved to macOS Keychain to read your plan quota meter from the Xiaomi MiMo console.")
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
              .tint(Color(hex: ProviderID.mimo.accentColorHex))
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
extraFields: tokenPlanImportExtraFields(
                    cookieField: SpendProviderCredentialField.mimoCookieHeader,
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
final class MimoWebSessionImportModel {
    let browser = SignInBrowser()
    var webView: WKWebView { browser.webView }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        let savedURL = KeychainService.shared.credential(for: .mimo)?.extraFields?[SpendProviderCredentialField.browserSessionURL]
        webView.load(URLRequest(url: BrowserSessionRefreshPolicy.validatedURL(savedURL, fallback: startURL)))
      }

    func captureSession() async throws -> (cookieHeader: String, reading: TokenPlanWebReading) {
        let cookieHeader = try await captureCookieHeader()
        guard let renderedText = await webView.renderedBodyText(),
              let reading = TokenPlanWebClient.parse(renderedText: renderedText),
              reading.quotaUsedPercent != nil else {
            throw MimoWebSessionImportError.noQuotaReading
        }
        return (cookieHeader, reading)
    }

    func captureCookieHeader() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "xiaomimimo.com" || domain.hasSuffix(".xiaomimimo.com")
          }

        guard !relevantCookies.isEmpty else {
            throw MimoWebSessionImportError.noCookiesFound
          }

        let header = relevantCookies
              .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
              .map { "\($0.name)=\($0.value)" }
              .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MimoWebSessionImportError.noCookiesFound
          }

        return header
      }

    static func clearStoredWebsiteData() {
        let store = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: dataTypes) { records in
            let mimoRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return name == "xiaomimimo.com" || name.hasSuffix(".xiaomimimo.com")
              }
            guard !mimoRecords.isEmpty else { return }
            store.removeData(ofTypes: dataTypes, for: mimoRecords) {}
          }
      }
}

private enum MimoWebSessionImportError: LocalizedError {
    case noCookiesFound
    case noQuotaReading

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No MiMo session cookies were found. Make sure you signed in to platform.xiaomimimo.com in the embedded browser first."
        case .noQuotaReading:
            return "The MiMo page is signed in, but its plan quota has not finished loading. Wait for the usage meter, then import again."
          }
      }
}
