import Foundation








// MARK: - AntigravitySessionAccess

#if os(macOS)
struct AntigravitySessionAccess {
    static let tokenFileName = AntigravityCLISignIn.tokenFileName

    /// The folder's token file. It may be missing: the default profile keeps
    /// its sign-in in the Keychain, and the fetch reports a vanished file
    /// instead of quietly keeping the last snapshot.
    let tokenFileURL: URL
    /// Whether this is the default CLI folder, whose sign-in is in the Keychain.
    let keychainFallbackAllowed: Bool
    let stop: () -> Void

    static func resolve(credentials: ProviderCredential?) -> AntigravitySessionAccess? {
        guard let bookmark = bookmarkData(from: credentials) else { return nil }
        var stale = false
        guard let selectedURL = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            bookmarkDataIsStale: &stale
        ) else { return nil }

        if stale {
            print("[AntigravityUsage] CLI session bookmark is stale; re-grant data-folder access.")
        }

        let didStart = selectedURL.startAccessingSecurityScopedResource()
        let rootURL = normalizedRoot(from: selectedURL)
        let tokenFileURL = rootURL.appendingPathComponent(tokenFileName)
        let keychainFallbackAllowed = AntigravityCLISignIn.isDefaultCLIFolder(
            rootURL,
            homeDirectory: ClaudeConfigDirKeychain.realHomeDirectory()
        )

        return AntigravitySessionAccess(
            tokenFileURL: tokenFileURL,
            keychainFallbackAllowed: keychainFallbackAllowed
        ) {
            if didStart { selectedURL.stopAccessingSecurityScopedResource() }
        }
    }

    private static func bookmarkData(from credentials: ProviderCredential?) -> Data? {
        if let value = credentials?.bookmarkData { return value }
        return credentials?.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
    }

    private static func normalizedRoot(from selectedURL: URL) -> URL {
        switch selectedURL.lastPathComponent {
        case tokenFileName:
            return selectedURL.deletingLastPathComponent()
        case ".gemini":
            return selectedURL.appendingPathComponent("antigravity-cli", isDirectory: true)
        default:
            return selectedURL
        }
    }
}
#else
struct AntigravitySessionAccess {
    static func resolve(credentials: ProviderCredential?) -> AntigravitySessionAccess? { nil }
    let tokenFileURL = URL(fileURLWithPath: "/dev/null")
    let keychainFallbackAllowed = false
    let stop: () -> Void = {}
}
#endif
