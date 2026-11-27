import SwiftUI
import WebKit

// MARK: - Meta Web Session Import View

struct MetaWebSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model = MetaWebSessionImportModel()
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    /// The user's Meta billing page. The project/team query params are
     /// preserved so the embedded browser lands on the right billing context.
    private let startURL = URL(string: "https://dev.meta.ai/billing/")!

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
            Text(importError ?? "No Meta session cookies were found in the embedded browser.")
         }
     }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProviderBrandIconView(providerID: .meta, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meta API web session")
                         .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, then import the active dev.meta.ai session into Keychain.")
                         .font(.subheadline)
                         .foregroundStyle(.secondary)
                 }

                Spacer()
             }
             .padding(.horizontal, 20)
             .padding(.top, 18)

            Text("We only capture cookies from this embedded Meta session. The session is saved to macOS Keychain to read your Meta API current balance and billing-period spend from dev.meta.ai/billing.")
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
             .tint(Color(hex: ProviderID.meta.accentColorHex))
             .disabled(isImporting)
         }
         .padding(20)
     }

    private func importCurrentSession() async {
        isImporting = true
        defer { isImporting = false }

        do {
            let cookieHeader = try await model.captureCookieHeader()
            let imported = CredentialImportService.ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: nil,
                extraFields: [
                     "metaCookieHeader": cookieHeader
                 ],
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
final class MetaWebSessionImportModel {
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
            return domain == "meta.ai" || domain.hasSuffix(".meta.ai")
                 || domain == "meta.com" || domain.hasSuffix(".meta.com")
         }

        guard !relevantCookies.isEmpty else {
            throw MetaWebSessionImportError.noCookiesFound
         }

        let header = relevantCookies
             .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
             .map { "\($0.name)=\($0.value)" }
             .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MetaWebSessionImportError.noCookiesFound
         }

        return header
     }

    static func clearStoredWebsiteData() {
        let store = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: dataTypes) { records in
            let metaRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return name == "meta.ai" || name.hasSuffix(".meta.ai")
                     || name == "meta.com" || name.hasSuffix(".meta.com")
             }
            guard !metaRecords.isEmpty else { return }
            store.removeData(ofTypes: dataTypes, for: metaRecords) {}
         }
     }
}

private enum MetaWebSessionImportError: LocalizedError {
    case noCookiesFound

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No Meta session cookies were found. Make sure you signed in to dev.meta.ai in the embedded browser first."
         }
     }
}

