import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif



// MARK: - KimiProviderClient (extension)

extension KimiProviderClient {
    func resolvedAuthorization(from credentials: ProviderCredential) async throws -> KimiAuthorization {
        if shouldUseOAuthFile(credentials) {
            return try await authorizationFromOAuthFile(credentials)
        }

        guard let token = credentials.normalizedAccessToken else {
            throw ProviderFetchError.notConfigured
        }
        return KimiAuthorization(accessToken: token, environment: nil)
    }
    func shouldUseOAuthFile(_ credentials: ProviderCredential) -> Bool {
        if credentials.extraFields?["kimiAuthMode"] == "oauthFile" {
            return true
        }

        guard credentials.normalizedAccessToken == nil,
              let endpoint = credentials.normalizedCustomEndpoint else {
            return false
        }

        return KimiCodeSignIn.isCLITokenFileName(URL(fileURLWithPath: endpoint).lastPathComponent)
    }
    func authorizationFromOAuthFile(_ credentials: ProviderCredential) async throws -> KimiAuthorization {
        guard let access = resolvedOAuthFileAccess(from: credentials) else {
            throw ProviderFetchError.notConfigured
        }

        let didStartAccessing = access.scopeURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                access.scopeURL.stopAccessingSecurityScopedResource()
            }
        }

        // Located inside the grant: the folder's `config.toml` says which
        // deployment, and so which token file, the CLI is using now.
        let selected = KimiCodeSignIn.locate(from: access.selectedURL)
        let migrated = migratedSignIn(from: selected)
        let signIn: KimiCodeSignIn
        if credentials.kimiBookmarkData == nil,
           let migrated,
           FileManager.default.isReadableFile(atPath: migrated.fileURL.path) {
            signIn = migrated
        } else {
            signIn = selected
        }

        let accessToken = try await KimiOAuthRefreshCoordinator.shared.accessToken(
            signIn: signIn,
            session: session,
            refreshDisabledMessage: migrated != nil && signIn == selected
                ? "Kimi Code moved its live session to ~/.kimi-code. Import ~/.kimi-code in Kimi settings so Limit Counter can resume refreshes."
                : nil
        )
        return KimiAuthorization(accessToken: accessToken, environment: signIn.environment)
    }
    /// The same sign-in in `~/.kimi-code`, for one still selected in the
    /// `~/.kimi` folder Kimi Code 0.26 moved away from.
    func migratedSignIn(from signIn: KimiCodeSignIn) -> KimiCodeSignIn? {
        guard signIn.configRoot.lastPathComponent == ".kimi" else { return nil }

        return KimiCodeSignIn.locate(
            from: signIn.configRoot
                .deletingLastPathComponent()
                .appendingPathComponent(".kimi-code", isDirectory: true)
        )
    }
    func resolvedOAuthFileAccess(from credentials: ProviderCredential) -> KimiOAuthFileAccess? {
        if let bookmarkData = credentials.kimiBookmarkData {
            #if os(macOS)
            var isStale = false
            if let resolvedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                return KimiOAuthFileAccess(selectedURL: resolvedURL, scopeURL: resolvedURL)
            }
            #endif
        }

        guard let path = credentials.normalizedCustomEndpoint else {
            return nil
        }
        let fileURL = URL(fileURLWithPath: path)
        return KimiOAuthFileAccess(selectedURL: fileURL, scopeURL: fileURL)
    }
}
