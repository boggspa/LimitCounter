import SwiftUI
import WebKit

// MARK: - Support
struct CursorSessionImportView: View {
    let onImport: (Result<CredentialImportService.ImportedCredential, Error>) -> Void

    /// Set when this view is hosted as a page inside the setup sheet. There,
    /// `dismiss` would tear down the whole sheet instead of returning to the
    /// provider's form, so the host supplies its own way back.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var model = CursorSessionImportModel()
    @State private var isImporting = false
    @State private var importError: String?
    @State private var showImportError = false

    private let startURL = URL(string: "https://cursor.com/login")!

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
            Text(importError ?? "No Cursor session cookies were found in the embedded browser.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "cursorarrow.rays")
                    .foregroundStyle(Color(hex: ProviderID.cursor.accentColorHex))
                    .font(.title2)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Cursor web session")
                        .font(.headline.weight(.semibold))

                    Text("Sign in inside the embedded browser, then import the active cursor.com session cookie into Keychain.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Text("We only capture cookies from this embedded Cursor session. The session is kept in this app's WebKit store so you can refresh it later without signing in again.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
        }
        .padding(.bottom, 14)
    }

    private var footer: some View {
        HStack {
            Text("After signing in, click Import Session to store a normalized cookie header in Keychain.")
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
            .tint(Color(hex: ProviderID.cursor.accentColorHex))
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
                    "cursorAuthMode": "cookie",
                    "cursorCookieHeader": cookieHeader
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



enum CursorSessionImportError: LocalizedError {
    case noCookiesFound

    var errorDescription: String? {
        switch self {
        case .noCookiesFound:
            return "No Cursor session cookies were found. Make sure you signed in to cursor.com in the embedded browser first."
        }
    }
}


