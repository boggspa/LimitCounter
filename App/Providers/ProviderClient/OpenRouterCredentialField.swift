import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OpenRouterCredentialField

enum OpenRouterCredentialField {
    /// The total credit the user loaded, stored in the same field as
    /// DeepSeek's and Meta's top-up totals
    /// (`SpendProviderCredentialField.manualTopUpTotal`).
    static let creditLoaded = "manualTopUpTotal"
    /// An optional management key, used only to read `/api/v1/credits`.
    static let managementKey = "openRouterManagementKey"
}

