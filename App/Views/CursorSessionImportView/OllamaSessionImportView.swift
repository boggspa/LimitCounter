import SwiftUI
import WebKit

// MARK: - Ollama Session Import View

struct OllamaSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model = OllamaSessionImportModel()
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    private let startURL = URL(string: "https://ollama.com/settings")!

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
            Text(importError ?? "No Ollama session cookies were found in the embedded browser.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "circle.grid.2x2.fill")
                    .foregroundStyle(Color(hex: ProviderID.ollama.accentColorHex))
                    .font(.title2)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Ollama web session")
                        .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, then import the active ollama.com session into Keychain.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Text("We only capture cookies from this embedded Ollama session. The session is saved to macOS Keychain to read your 5-hour, Weekly, or monthly included-usage budget.")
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
            .tint(Color(hex: ProviderID.ollama.accentColorHex))
            .disabled(isImporting)
        }
        .padding(20)
    }

    private func importCurrentSession() async {
        isImporting = true
        defer { isImporting = false }

        do {
            let sessionToken = try await model.captureSessionCookie()
            let imported = CredentialImportService.ImportedCredential(
                accessToken: sessionToken,
                accountIdentifier: nil,
                customEndpoint: nil,
                extraFields: [
                    "ollamaCookie": sessionToken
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
final class OllamaSessionImportModel {
    let browser = SignInBrowser()
    var webView: WKWebView { browser.webView }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        webView.load(URLRequest(url: startURL))
    }

    func captureSessionCookie() async throws -> String {
        let cookies = try await webView.allCookies()
        let relevantCookies = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "ollama.com" || domain.hasSuffix(".ollama.com") || domain == "ollama.ai" || domain.hasSuffix(".ollama.ai")
        }

        if let secureSession = relevantCookies.first(where: { $0.name == "__Secure-session" }) {
            return secureSession.value
        }

        if let anySession = relevantCookies.first(where: { $0.name.lowercased().contains("session") }) {
            return anySession.value
        }

        guard !relevantCookies.isEmpty else {
            throw OllamaSessionImportError.noCookiesFound
        }

        let header = relevantCookies
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")

        return header
    }
}

private enum OllamaSessionImportError: LocalizedError {
    case noCookiesFound

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No Ollama session cookies were found. Make sure you signed in to ollama.com in the embedded browser first."
        }
    }
}

