import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - APIUsageCredentialField

/// Admin keys that read a Console / organisation bill. They live beside the
/// account's own credential in Keychain (`ProviderCredential.extraFields`),
/// are never injected anywhere, and only ever reach the vendor's documented
/// cost endpoint. Mirrors TaskWraith's API usage key store so both apps
/// describe the same figure the same way.
enum APIUsageCredentialField {
    /// Anthropic Admin API key (`sk-ant-admin01-…`), stored on the Claude card.
    static let anthropicAdminKey = "anthropicAdminAPIKey"
    static let anthropicPrepaidAmountUSD = "anthropicPrepaidAmountUSD"
    static let anthropicPrepaidStartDate = "anthropicPrepaidStartDate"
    /// OpenAI organisation admin key, stored on the Codex card.
    static let openAIAdminKey = "openaiAdminAPIKey"
    /// Optional `proj_…` id that narrows the OpenAI bill to one project.
    static let openAIProjectID = "openaiCostProjectID"

    static func adminKey(for provider: APIUsageReportProvider, in credentials: ProviderCredential?) -> String? {
        let field = provider == .anthropic ? anthropicAdminKey : openAIAdminKey
        let stored = credentials?.extraFields?[field]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Honor an Admin key saved in the older, single-token form too, but
        // never turn the subscription's OAuth token into an API credential.
        let legacy = provider == .anthropic && credentials?.normalizedAccessToken?.hasPrefix("sk-ant-admin") == true
            ? credentials?.normalizedAccessToken : nil
        let value = stored.isEmpty ? (legacy ?? "") : stored
        guard !value.isEmpty, value.utf8.count <= 4096 else { return nil }
        return value
    }

    /// A `proj_…` identifier is not a credential, but it is query input, so
    /// anything outside the documented id alphabet is dropped rather than sent.
    static func openAIProjectID(in credentials: ProviderCredential?) -> String? {
        let value = credentials?.extraFields?[openAIProjectID]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty, value.count <= 128,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return nil
        }
        return value
    }
}

