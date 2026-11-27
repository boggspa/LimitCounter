import SwiftUI
import WebKit

// MARK: - Mistral Session Import View

struct MistralSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    private let signsInSeparately: Bool
    @State private var model: MistralSessionImportModel
    @State private var isImporting = false
    @State private var isForgettingSignIn = false
    @State private var importError: String?
    @State private var showImportError = false

    /// `account` picks the browser store the sign-in lands in: a second
    /// Mistral account signs in on its own, so importing it cannot sign the
    /// other out.
    init(
        account: ProviderAccountKey = .primary(.mistral),
        onImport: @escaping (Result<CredentialImportService.ImportedCredential, Error>) -> Void,
        onClose: (() -> Void)? = nil
    ) {
        self.onImport = onImport
        self.onClose = onClose
        signsInSeparately = ProviderWebSessionStore.identifier(for: account) != nil
        _model = State(initialValue: MistralSessionImportModel(account: account))
    }

    private let startURL = URL(string: "https://admin.mistral.ai/subscription")!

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
            Text(importError ?? "No Mistral session cookies were found in the embedded browser.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "m.square.fill")
                    .foregroundStyle(Color(hex: ProviderID.mistral.accentColorHex))
                    .font(.title2)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Mistral web session")
                        .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, then import the active admin.mistral.ai session into Keychain.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Text("We only capture cookies from this embedded Mistral session to read your live API usage and Vibe Code usage quotas from admin.mistral.ai/subscription.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)

            Text(signsInSeparately
                ? "This account signs in separately from your other Mistral accounts, so signing in here leaves them signed in."
                : "To switch Mistral accounts, choose Use Another Account. Mistral's own Log out also ends the session on Mistral's side, which disconnects any account that imported it.")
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

            // Forgets the sign-in in this browser only. Mistral's own Log out
            // would end the session on the server, and with it any copy of
            // that session another account already imported.
            Button("Use Another Account") {
                Task {
                    isForgettingSignIn = true
                    defer { isForgettingSignIn = false }
                    await model.forgetSignIn(thenLoad: startURL)
                }
            }
            .buttonStyle(.bordered)
            .disabled(isImporting || isForgettingSignIn)
            .help("Signs this browser out of Mistral without logging the session out on Mistral's servers.")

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
            .tint(Color(hex: ProviderID.mistral.accentColorHex))
            .disabled(isImporting || isForgettingSignIn)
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
                    "mistralCookieHeader": cookieHeader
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
final class MistralSessionImportModel {
    static let siteDomains = ["mistral.ai"]

    let browser: SignInBrowser
    var webView: WKWebView { browser.webView }

    init(account: ProviderAccountKey) {
        browser = SignInBrowser(dataStore: ProviderWebSessionStore.dataStore(for: account))
    }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        webView.load(URLRequest(url: startURL))
    }

    func forgetSignIn(thenLoad startURL: URL) async {
        await browser.forgetSignIn(forDomains: Self.siteDomains, thenLoad: startURL)
    }

    func captureCookieHeader() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            SignInSiteData.belongs(cookie.domain, to: Self.siteDomains)
        }

        guard !relevantCookies.isEmpty else {
            throw MistralSessionImportError.noCookiesFound
        }

        let header = relevantCookies
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")

        guard !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MistralSessionImportError.noCookiesFound
        }

        return header
    }
}

private enum MistralSessionImportError: LocalizedError {
    case noCookiesFound

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No Mistral session cookies were found. Make sure you signed in to admin.mistral.ai in the embedded browser first."
         }
     }
}

