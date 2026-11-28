import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexSessionCredentialReader

enum CodexSessionCredentialReader {
    /// A stored token this close to expiry is not worth sending.
    static let backupExpiryMargin: TimeInterval = 5 * 60

    static func resolve(
        _ stored: ProviderCredential,
        authFile: CodexSessionCredentialValues?,
        now: Date
    ) -> CodexCredentialResolution {
        let storedIdentity = stored.normalizedAccessToken.flatMap(CodexAccountIdentity.decode(accessToken:))
        guard let authFile else {
            return .use(stored, identity: storedIdentity, rotatedToken: false)
        }

        let fileIdentity = CodexAccountIdentity.decode(accessToken: authFile.accessToken)
            ?? authFile.accountIdentifier.map { CodexAccountIdentity(accountID: $0, accountUserID: nil) }
        let rotated = ProviderCredential(
            accessToken: authFile.accessToken,
            accountIdentifier: fileIdentity?.accountID ?? stored.accountIdentifier,
            customEndpoint: stored.customEndpoint,
            extraFields: stored.extraFields,
            bookmarkData: stored.bookmarkData
        )
        guard let pinned = CodexAccountPin.pinned(in: stored),
              let fileIdentity,
              !fileIdentity.isSameAccount(as: pinned) else {
            return .use(
                rotated,
                identity: fileIdentity,
                rotatedToken: authFile.accessToken != stored.normalizedAccessToken
            )
        }

        var backup: ProviderCredential?
        if let storedIdentity,
           storedIdentity.isSameAccount(as: pinned),
           let expiresAt = storedIdentity.expiresAt,
           expiresAt.timeIntervalSince(now) > backupExpiryMargin {
            backup = ProviderCredential(
                accessToken: stored.accessToken,
                accountIdentifier: storedIdentity.accountID,
                customEndpoint: stored.customEndpoint,
                extraFields: stored.extraFields,
                bookmarkData: stored.bookmarkData
            )
        }
        return .switched(
            folder: stored.normalizedCustomEndpoint,
            pinned: pinned,
            current: fileIdentity,
            backup: backup
        )
    }

    static func readAuthFile(for credentials: ProviderCredential) -> CodexSessionCredentialValues? {
        guard let source = credentials.extraFields?["codexAuthSource"],
              source == "directory" || source == "file",
              let scopedURL = resolvedScopedURL(from: credentials, source: source) else {
            return nil
        }

        let didStartAccessing = scopedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                scopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let authURL = source == "directory"
            ? scopedURL.appendingPathComponent("auth.json")
            : scopedURL
        guard let data = try? Data(contentsOf: authURL, options: [.mappedIfSafe]),
              data.count <= 2 * 1024 * 1024,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return CodexSessionCredentialParser.parse(json)
    }

    private static func resolvedScopedURL(
        from credentials: ProviderCredential,
        source: String
    ) -> URL? {
        let bookmarkData = credentials.bookmarkData
            ?? credentials.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
        if let bookmarkData {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }

        guard let path = credentials.normalizedCustomEndpoint else { return nil }
        return URL(fileURLWithPath: path, isDirectory: source == "directory")
    }
}

