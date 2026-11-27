import SwiftUI
import WebKit

// MARK: - Muse Code Subscription Import View

struct MuseSubscriptionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model = MuseSubscriptionImportModel()
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    /// The user's Meta usage page. The project/team query params are
     /// preserved so the embedded browser lands on the right usage context.
    private let startURL = URL(string: "https://dev.meta.ai/usage/")!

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
            Text(importError ?? "No Muse Code subscription meters were found in the embedded browser.")
         }
     }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProviderBrandIconView(providerID: .meta, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Muse Code subscription session")
                         .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, wait for the subscription meters, then import the active dev.meta.ai session into Keychain.")
                         .font(.subheadline)
                         .foregroundStyle(.secondary)
                 }

                Spacer()
             }
             .padding(.horizontal, 20)
             .padding(.top, 18)

            Text("Uses this browser session to read Muse Code Current usage and Weekly limit, at most hourly. If Meta blocks a request, automatic checks pause for six hours.")
                 .font(.footnote)
                 .foregroundStyle(.secondary)
                 .padding(.horizontal, 20)
         }
         .padding(.bottom, 14)
     }

    private var footer: some View {
        HStack {
            Text("After the Current usage and Weekly limit meters appear, import the session.")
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
            let session = try await model.captureSession()
            let imported = CredentialImportService.ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: nil,
extraFields: museSubscriptionImportExtraFields(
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
final class MuseSubscriptionImportModel {
    let browser = SignInBrowser()
    var webView: WKWebView { browser.webView }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        let savedURL = KeychainService.shared.credential(for: .meta)?.extraFields?[SpendProviderCredentialField.browserSessionURL]
        webView.load(URLRequest(url: BrowserSessionRefreshPolicy.validatedURL(savedURL, fallback: startURL)))
     }

    func captureSession() async throws -> (cookieHeader: String, reading: MuseSubscriptionWebReading) {
        let cookieHeader = try await captureCookieHeader()
        guard let renderedText = await webView.renderedBodyText(),
              let reading = MuseSubscriptionWebClient.parse(renderedText: renderedText, now: Date()) else {
            throw MuseSubscriptionImportError.noSubscriptionReading
        }
        return (cookieHeader, reading)
    }

    private func captureCookieHeader() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "meta.ai" || domain.hasSuffix(".meta.ai")
                 || domain == "meta.com" || domain.hasSuffix(".meta.com")
         }

        guard !relevantCookies.isEmpty else {
            throw MuseSubscriptionImportError.noCookiesFound
         }

        let header = relevantCookies
             .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
             .map { "\($0.name)=\($0.value)" }
             .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MuseSubscriptionImportError.noCookiesFound
         }

        return header
     }
}

private enum MuseSubscriptionImportError: LocalizedError {
    case noCookiesFound
    case noSubscriptionReading

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No Meta session cookies were found. Make sure you signed in to dev.meta.ai in the embedded browser first."
        case .noSubscriptionReading:
            return "The Meta usage page is signed in, but no Muse Code subscription meters were found. Wait for the Current usage and Weekly limit cards to load, then import again."
         }
     }
}

private func museSubscriptionImportExtraFields(
    cookieHeader: String,
    reading: MuseSubscriptionWebReading,
    url: URL?
) -> [String: String] {
    var fields = browserSessionImportFields(url: url).merging([
        SpendProviderCredentialField.metaCookieHeader: cookieHeader,
        SpendProviderCredentialField.museCachedAt: ISO8601DateFormatter().string(from: Date())
    ], uniquingKeysWith: { _, new in new })
    if let currentPercent = reading.currentUsedPercent {
        fields[SpendProviderCredentialField.museCachedCurrentPercent] = String(currentPercent)
    }
    if let weeklyPercent = reading.weeklyUsedPercent {
        fields[SpendProviderCredentialField.museCachedWeeklyPercent] = String(weeklyPercent)
    }
    if let planName = reading.planName?.trimmingCharacters(in: .whitespacesAndNewlines),
       !planName.isEmpty {
        fields[SpendProviderCredentialField.museCachedPlanName] = planName
    }
    if let weeklyResetAt = reading.weeklyResetAt {
        fields[SpendProviderCredentialField.museCachedWeeklyResetAt] = ISO8601DateFormatter().string(from: weeklyResetAt)
    }
    // The current window rolls in hours, so this only stays useful until it
    // lapses; the meter drops the reset rather than showing a past time.
    if let currentResetAt = reading.currentResetAt {
        fields[SpendProviderCredentialField.museCachedCurrentResetAt] = ISO8601DateFormatter().string(from: currentResetAt)
    }
    return fields
}

