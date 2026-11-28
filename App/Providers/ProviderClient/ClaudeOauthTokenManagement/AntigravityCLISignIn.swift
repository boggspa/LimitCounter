import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - AntigravityCLISignIn

/// Where the Antigravity CLI keeps its sign-in.
///
/// Older CLIs wrote it to `antigravity-oauth-token` in their data folder. The
/// 1.5 line keeps the default profile's sign-in in the macOS Keychain instead
/// (service `gemini`, account `antigravity`, through go-keyring) and the file
/// is gone, while a profile run with another `HOME` still writes the file.
/// The Keychain item belongs to the default profile only, so it is never
/// offered for any other folder: a second account's card must not quietly
/// show the main account's quota.
nonisolated enum AntigravityCLISignIn {
    static let tokenFileName = "antigravity-oauth-token"
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"

    /// `~/.gemini/antigravity-cli`, the folder whose sign-in lives in the
    /// Keychain.
    static func isDefaultCLIFolder(_ root: URL, homeDirectory: String) -> Bool {
        let defaultRoot = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-cli", isDirectory: true)
        return normalizedPath(root) == normalizedPath(defaultRoot)
    }

    /// Whether a granted folder can provide a sign-in: its own token file, or
    /// the Keychain for the default folder.
    static func folderProvidesSignIn(_ root: URL, homeDirectory: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(tokenFileName).path)
            || isDefaultCLIFolder(root, homeDirectory: homeDirectory)
    }

    /// go-keyring stores `go-keyring-base64:<base64>` (or, from older
    /// versions, `go-keyring-encoded:<hex>`); plain JSON is accepted too.
    static func sessionData(fromKeychainPayload payload: Data) -> Data? {
        guard let text = String(data: payload, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        let base64Prefix = "go-keyring-base64:"
        let hexPrefix = "go-keyring-encoded:"
        if text.hasPrefix(base64Prefix) {
            return Data(base64Encoded: String(text.dropFirst(base64Prefix.count)))
        }
        if text.hasPrefix(hexPrefix) {
            return ClaudeCodeSecurityToolReader.hexDecoded(text.dropFirst(hexPrefix.count))
        }
        if text.hasPrefix("{") {
            return Data(text.utf8)
        }
        return nil
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

