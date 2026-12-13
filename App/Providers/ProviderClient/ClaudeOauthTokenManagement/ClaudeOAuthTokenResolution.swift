import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeOAuthTokenResolution

/// Resolves Anthropic OAuth access tokens.
///
/// Claude Code owns this credential outright: it mints the eight-hour tokens
/// and it is the only thing that renews them. Limit Counter reads the CLI's
/// keychain item, caches what it finds, and does nothing else. It never writes
/// that item and never runs the refresh grant on the CLI's lineage.
///
/// Both of those used to happen and both broke the CLI. A cross-app write
/// resets the item's keychain grant, after which Claude Code's own
/// `security find-generic-password` — which it runs several times a minute —
/// asks for the login keychain password on every single read. Renewing the
/// shared lineage was the other half of the trap: a rotated refresh token
/// leaves the CLI holding a dead one.
///
/// The price is that the meters go quiet once Claude Code has been idle for
/// longer than a token lifetime. Running the CLI brings them straight back.
enum ClaudeOAuthTokenResolution {
    case token(ClaudeQuotaCredential)
    case unavailable
    case requiresUserInitiatedRecovery
    /// Claude Code's item is there and current, but macOS will not hand it
    /// to Limit Counter without the user approving the access again.
    case requiresKeychainReapproval
}


// MARK: - ClaudeCodeKeychainReadResult

/// What a read of Claude Code's item means for the token manager, once the
/// payload has been parsed inside the actor.
nonisolated enum ClaudeCodeKeychainReadResult {
    case credentials(ClaudeOAuthCredentials)
    case needsUserApproval
    case unavailable
}

