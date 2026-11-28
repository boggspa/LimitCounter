import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexCredentialSaving

/// Where a Codex account's rotated token and pin are saved. A protocol, not
/// a stored `@Sendable async` closure: converting the keychain closure under
/// the app's default MainActor isolation handed it a corrupt account key and
/// crashed the first sync that saved a token.
protocol CodexCredentialSaving {
    @MainActor func save(_ credential: ProviderCredential, for account: ProviderAccountKey)
}


// MARK: - KeychainCodexCredentialSaver

/// Writes a rotated token and the pin back over the same grant only: an
/// account re-imported meanwhile keeps its new grant.
struct KeychainCodexCredentialSaver: CodexCredentialSaving {
    @MainActor func save(_ credential: ProviderCredential, for account: ProviderAccountKey) {
        guard let current = KeychainService.shared.credential(for: account),
              current.customEndpoint == credential.customEndpoint,
              let currentPin = CodexAccountPin.pinned(in: current),
              let newPin = CodexAccountPin.pinned(in: credential),
              currentPin.isSameAccount(as: newPin) else {
            return
        }
        if !KeychainService.shared.save(credential, for: account) {
            print("[CodexSessionProvider] Failed to save the rotated Codex session for \(account.rawValue)")
        }
    }
}

