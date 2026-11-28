import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - persistImportedCookieHeader

nonisolated func persistImportedCookieHeader(
    _ cookieHeader: String,
    providerID: ProviderID,
    field: String
) async -> Bool {
    await persistImportedCookieHeader(cookieHeader, account: .primary(providerID), field: field)
}


// MARK: - persistImportedCookieHeader

/// Saves a rotated session into the keychain item of the account that sent
/// it. Filed under the provider alone, a second account's rotation replaced
/// the first account's session with its own.

