import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexAccountSwitchedError

/// Raised when a Codex account's granted folder is signed in to another
/// ChatGPT account and the account has nothing of its own left to show. The
/// coordinator must not keep the previous snapshot: once the folder switched,
/// that snapshot may already be the other account's.
nonisolated struct CodexAccountSwitchedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

