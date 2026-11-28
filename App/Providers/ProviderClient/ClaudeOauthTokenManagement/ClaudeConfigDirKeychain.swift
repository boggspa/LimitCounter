import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeConfigDirKeychain

/// Reads the two keychain entries we treat as token stores:
///   1. Claude Code CLI's own entry  (service "Claude Code-credentials")
///   2. Our backup entry             (service "...ClaudeOAuthMirror")
///
/// Limit Counter only ever *reads* entry 1, and only writes entry 2. That
/// asymmetry is load-bearing: a cross-app write to Claude Code's item resets
/// its keychain grant, and the CLI reads that item by shelling out to
/// `security find-generic-password` several times a minute — so every one of
/// those reads then puts up a "security wants to access key" password prompt
/// until the user runs /login and the CLI recreates the item.
/// How Claude Code names its keychain item for a given config directory.
///
/// Verified against the CLI (2.1.280): the service is `Claude Code-credentials`
/// when `CLAUDE_CONFIG_DIR` is unset, and `Claude Code-credentials-<h>` when
/// it is set, where `<h>` is the first eight hex characters of the SHA-256 of
/// the directory string (NFC-normalised). The account is always the login
/// user name. This is what lets a second config folder be a second account.
nonisolated enum ClaudeConfigDirKeychain {
    static let baseService = "Claude Code-credentials"

    static func serviceName(forConfigDir configDir: String) -> String {
        "\(baseService)-\(hashSuffix(for: configDir))"
    }

    static func hashSuffix(for configDir: String) -> String {
        let normalized = configDir.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(8))
    }

    /// The item names worth trying for a config folder, best guess first.
    ///
    /// The CLI hashes the environment variable's exact text, which the app
    /// never sees; it sees the folder the user granted. A trailing slash or a
    /// symlinked home changes the hash, so a couple of spellings are tried.
    /// The default folder (`~/.claude`) reads the bare item first, because
    /// that is what an unset `CLAUDE_CONFIG_DIR` produces, and the hashed one
    /// second for shells that export the default path explicitly.
    static func serviceNameCandidates(forConfigDir configDir: String?, defaultConfigDir: String) -> [String] {
        let trimmed = configDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = trimmed.isEmpty ? defaultConfigDir : trimmed
        let spellings = pathSpellings(path)
        let hashed = spellings.map(serviceName(forConfigDir:))
        if pathSpellings(defaultConfigDir).contains(where: { spellings.contains($0) }) {
            return [baseService] + hashed
        }
        return hashed
    }

    /// Whether Claude Code has rewritten its item since Limit Counter copied
    /// it.
    ///
    /// Verified against the CLI (2.1.282): every renewal and every `/login`,
    /// including one to a different account, rewrites the item with
    /// `security add-generic-password -U`, and `/logout` deletes it. So a
    /// newer modification date means our copy may be stale, or not even the
    /// same account. Keychain dates resolve to whole seconds and the copy is
    /// only ever taken after the CLI's write, so an equal date is our copy of
    /// that write. Without both dates there is nothing to compare.
    static func claudeCodeRewroteItem(claudeCodeModifiedAt: Date?, copyModifiedAt: Date?) -> Bool {
        guard let claudeCodeModifiedAt, let copyModifiedAt else { return false }
        return claudeCodeModifiedAt > copyModifiedAt
    }

    /// The user's real home folder. Inside the App Sandbox `NSHomeDirectory()`
    /// is the container, and Claude Code's folders and keychain live outside.
    static func realHomeDirectory() -> String {
        let homePath = NSHomeDirectory()
        if let range = homePath.range(of: "/Library/Containers/") {
            return String(homePath[..<range.lowerBound])
        }
        return homePath
    }

    private static func pathSpellings(_ path: String) -> [String] {
        var seen: [String] = []
        let withoutSlash = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let realHome = realHomeDirectory()
        for candidate in [withoutSlash, withoutSlash + "/"] {
            for spelled in [candidate, candidate.replacingOccurrences(of: realHome, with: "~")] where !seen.contains(spelled) {
                seen.append(spelled)
            }
        }
        return seen
    }

    /// The command that runs Claude Code as one account. The CLI renews only
    /// the item for the `CLAUDE_CONFIG_DIR` it runs with, so a bare `claude`
    /// never renews a second account's sign-in. The folder is written from
    /// `~` where it can be: the shell expands it to the same text the item's
    /// hash was taken over.
    static func cliCommand(forConfigDir configDir: String?, defaultConfigDir: String) -> String {
        let trimmed = configDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let spellings = pathSpellings(trimmed)
        guard !trimmed.isEmpty,
              !pathSpellings(defaultConfigDir).contains(where: { spellings.contains($0) }) else {
            return "claude"
        }
        let path = trimmed.hasSuffix("/") && trimmed.count > 1 ? String(trimmed.dropLast()) : trimmed
        let fromHome = spellings.first { $0.hasPrefix("~/") && !$0.hasSuffix("/") } ?? path
        let written = fromHome.contains(where: \.isWhitespace) ? "\"\(path)\"" : fromHome
        return "CLAUDE_CONFIG_DIR=\(written) claude"
    }

    /// Renews an account's sign-in without a model call: `/usage` is a local
    /// command that needs a valid token, so the CLI renews one first.
    static func renewCommand(forConfigDir configDir: String?, defaultConfigDir: String) -> String {
        cliCommand(forConfigDir: configDir, defaultConfigDir: defaultConfigDir) + " -p /usage"
    }
}

