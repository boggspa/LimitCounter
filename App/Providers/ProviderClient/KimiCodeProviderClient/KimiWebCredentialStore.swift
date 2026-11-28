import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiWebCredentialStore

actor KimiWebCredentialStore {
    static let shared = KimiWebCredentialStore()
    private let updateFields: @MainActor ([String: String], ProviderAccountKey) -> Bool

    init(updateFields: @escaping @MainActor ([String: String], ProviderAccountKey) -> Bool = {
        KeychainService.shared.updateExtraFields($0, for: $1)
    }) {
        self.updateFields = updateFields
    }

    func persist(_ tokens: KimiWebSessionTokens, for account: ProviderAccountKey) async -> Bool {
        var updates = ["kimiWebAccessToken": tokens.accessToken]
        if let refreshToken = tokens.refreshToken {
            updates["kimiWebRefreshToken"] = refreshToken
        }

        let persistedUpdates = updates
        let didPersist = await updateFields(persistedUpdates, account)
        if !didPersist {
            print("[KimiWebCredentialStore] Failed to persist rotated web-session tokens")
        }
        return didPersist
    }
}

