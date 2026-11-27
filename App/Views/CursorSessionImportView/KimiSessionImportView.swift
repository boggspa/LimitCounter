import SwiftUI
import WebKit

// MARK: - Kimi Session Import View

struct KimiWebSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model: KimiWebSessionImportModel
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    private let startURL = URL(string: "https://www.kimi.ai/membership/subscription?tab=quota")!

    init(
        account: ProviderAccountKey = .primary(.kimi),
        onImport: @escaping (Result<CredentialImportService.ImportedCredential, Error>) -> Void,
        onClose: (() -> Void)? = nil
    ) {
        self.onImport = onImport
        self.onClose = onClose
        _model = State(initialValue: KimiWebSessionImportModel(account: account))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProviderBrandIconView(providerID: .kimi, size: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kimi web session")
                            .font(.headline.weight(.semibold))
                        Text("Sign in inside the embedded browser, then import the active kimi.ai session into Keychain.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                Text("Limit Counter stores only the web session tokens needed to read your Kimi Code 5-hour usage and your shared monthly membership-credit percentage, with their reset times.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Divider()

            SignInBrowserView(browser: model.browser)
                .frame(minWidth: 720, minHeight: 560)

            Divider()

            HStack {
                Text("After the My Quota page appears, import the session.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { close() }
                    .buttonStyle(.bordered)
                Button {
                    Task { await importCurrentSession() }
                } label: {
                    if isImporting {
                        ProgressView()
                            .progressViewStyle(.circular)
                    } else {
                        Text("Import Session")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: ProviderID.kimi.accentColorHex))
                .disabled(isImporting)
            }
            .padding(20)
        }
        .frame(minWidth: 760, minHeight: 720)
        .onAppear { model.load(startURL: startURL) }
        .alert("Could Not Import Session", isPresented: $showImportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "No signed-in Kimi web session was found.")
        }
    }

    private func importCurrentSession() async {
        isImporting = true
        defer { isImporting = false }

        do {
            let tokens = try await model.captureSessionTokens()
            var fields = ["kimiWebAccessToken": tokens.accessToken]
            if let refreshToken = tokens.refreshToken {
                fields["kimiWebRefreshToken"] = refreshToken
            }
            onImport(
                .success(
                    CredentialImportService.ImportedCredential(
                        accessToken: nil,
                        accountIdentifier: nil,
                        customEndpoint: nil,
                        extraFields: fields,
                        bookmarkData: nil
                    )
                )
            )
            close()
        } catch {
            importError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showImportError = true
        }
    }
}

@MainActor
final class KimiWebSessionImportModel {
    let browser: SignInBrowser
    var webView: WKWebView { browser.webView }

    init(account: ProviderAccountKey = .primary(.kimi)) {
        browser = SignInBrowser(dataStore: ProviderWebSessionStore.dataStore(for: account))
    }

    func load(startURL: URL) {
        guard webView.url == nil else { return }
        webView.load(URLRequest(url: startURL))
    }

    func captureSessionTokens() async throws -> KimiWebSessionTokens {
        let script = """
        JSON.stringify({
          accessToken: window.localStorage.getItem('access_token'),
          refreshToken: window.localStorage.getItem('refresh_token')
        })
        """
        guard let result = try await webView.evaluateJavaScript(script) as? String,
              let data = result.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = (payload["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty else {
            throw KimiWebSessionImportError.noSessionFound
        }
        let refreshToken = (payload["refreshToken"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return KimiWebSessionTokens(
            accessToken: accessToken,
            refreshToken: refreshToken?.isEmpty == false ? refreshToken : nil
        )
    }
}

private enum KimiWebSessionImportError: LocalizedError {
    case noSessionFound

    var errorDescription: String? {
        "No Kimi web session was found. Sign in and wait for the My Quota page to finish loading before importing."
    }
}

