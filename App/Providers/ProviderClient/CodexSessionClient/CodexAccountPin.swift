import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexAccountPin

/// The ChatGPT account each Codex account in the app was granted as. A
/// granted folder is only followed while its `auth.json` still belongs to
/// that account: the Codex desktop app and a bare `codex login` sign in to
/// `~/.codex` whatever `CODEX_HOME` other accounts use, and adopting the new
/// sign-in showed a second account's quota under the first account's name.
enum CodexAccountPin {
    static let accountIDKey = "codexPinnedAccountID"
    static let accountUserIDKey = "codexPinnedAccountUserID"

    /// Pinned fields win. A grant from before pinning is pinned by the token
    /// it stored when it was granted, then by the account id it stored.
    static func pinned(in credential: ProviderCredential) -> CodexAccountIdentity? {
        let fields = credential.extraFields ?? [:]
        if let accountID = fields[accountIDKey], !accountID.isEmpty {
            let userID = fields[accountUserIDKey].flatMap { $0.isEmpty ? nil : $0 }
            return CodexAccountIdentity(accountID: accountID, accountUserID: userID)
        }
        if let token = credential.normalizedAccessToken,
           let identity = CodexAccountIdentity.decode(accessToken: token) {
            return CodexAccountIdentity(accountID: identity.accountID, accountUserID: identity.accountUserID)
        }
        if let accountID = credential.normalizedAccountIdentifier {
            return CodexAccountIdentity(accountID: accountID, accountUserID: nil)
        }
        return nil
    }

    static func isPinned(_ credential: ProviderCredential) -> Bool {
        !(credential.extraFields?[accountIDKey] ?? "").isEmpty
    }

    /// The stored credential with a newer token of the same account, and the
    /// pin written out. The stored token is the account's own fallback once
    /// its folder is signed in to someone else, so it is kept current.
    static func updated(
        _ stored: ProviderCredential,
        accessToken: String,
        identity: CodexAccountIdentity
    ) -> ProviderCredential {
        var fields = stored.extraFields ?? [:]
        fields[accountIDKey] = identity.accountID
        if let userID = identity.accountUserID {
            fields[accountUserIDKey] = userID
        }
        return ProviderCredential(
            accessToken: accessToken,
            accountIdentifier: identity.accountID,
            customEndpoint: stored.customEndpoint,
            extraFields: fields,
            bookmarkData: stored.bookmarkData
        )
    }
}

