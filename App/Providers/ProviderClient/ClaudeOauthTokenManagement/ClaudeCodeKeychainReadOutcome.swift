import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeCodeKeychainReadOutcome

/// What one attempt to read Claude Code's credential produced.
nonisolated enum ClaudeCodeKeychainReadOutcome: Equatable, Sendable {
    /// The item's JSON payload and the route that produced it.
    case payload(Data, via: ClaudeCodeKeychainReadRoute, service: String)
    /// The item exists, but macOS will not hand it over without asking, and
    /// this cycle was not allowed to ask.
    case needsUserApproval(service: String)
    /// No item under any candidate name, and no plaintext fallback.
    case unavailable
}

