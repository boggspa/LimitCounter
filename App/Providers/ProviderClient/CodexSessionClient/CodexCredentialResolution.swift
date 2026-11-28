import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexCredentialResolution

/// What a Codex account should fetch with.
enum CodexCredentialResolution {
    /// The credential to use. `rotatedToken` is set when the granted folder
    /// holds a newer token of the pinned account than the stored one.
    case use(ProviderCredential, identity: CodexAccountIdentity?, rotatedToken: Bool)
    /// The granted folder is signed in to a different ChatGPT account.
    /// `backup` is the account's own stored token while it is still valid.
    case switched(
        folder: String?,
        pinned: CodexAccountIdentity,
        current: CodexAccountIdentity,
        backup: ProviderCredential?
    )
}

