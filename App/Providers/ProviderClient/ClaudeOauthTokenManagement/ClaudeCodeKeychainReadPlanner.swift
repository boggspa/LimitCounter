import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeCodeKeychainReadRoute

/// How Claude Code's credential was, or could be, read.
nonisolated enum ClaudeCodeKeychainReadRoute: Equatable, Sendable {
    /// `/usr/bin/security find-generic-password`, the way Claude Code itself
    /// reads the item. Never prompts, because the tool is the item's creator
    /// and every rewrite keeps trusting it.
    case securityTool
    /// `SecItemCopyMatching` flagged non-interactive: it fails instead of
    /// prompting.
    case inProcessSilent
    /// `SecItemCopyMatching` allowed to prompt. Only on an explicit refresh,
    /// and only when nothing silent could work.
    case inProcessInteractive
    /// `<config dir>/.credentials.json`, which the CLI writes only when its
    /// keychain write failed.
    case plaintextFile

    var logName: String {
        switch self {
        case .securityTool:         return "/usr/bin/security"
        case .inProcessSilent:      return "a silent in-process read"
        case .inProcessInteractive: return "an in-process read that may ask for authorization"
        case .plaintextFile:        return "the CLI's plaintext fallback file"
        }
    }
}


// MARK: - ClaudeCodeKeychainReadPlanner

/// Which reads to attempt, in order, given what the item's access list says.
///
/// The `security` tool comes first whenever the item trusts it, which is the
/// normal state of a Claude Code item: that read works across every renewal
/// and never asks. A silent in-process read follows while macOS still trusts
/// this app. A prompting read is the last resort and only exists on an
/// explicit refresh, so background refreshes can never put up the dialog —
/// a background cycle that finds nothing silent simply leaves the meters on
/// the cached reading and says what to do.
nonisolated enum ClaudeCodeKeychainReadPlanner {
    static func routes(
        for access: ClaudeCodeKeychainItemAccess,
        allowsInteraction: Bool
    ) -> [ClaudeCodeKeychainReadRoute] {
        var routes: [ClaudeCodeKeychainReadRoute] = []
        if access.securityTool == .trusted {
            routes.append(.securityTool)
        }
        if access.thisApp == .trusted {
            routes.append(.inProcessSilent)
        }
        if allowsInteraction {
            routes.append(.inProcessInteractive)
        }
        return routes
    }
}

