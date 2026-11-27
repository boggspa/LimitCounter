import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Fetch Error

public enum ProviderFetchError: LocalizedError {
    case notConfigured
    case invalidCredential
    case credentialExpired(String)
    case networkError(underlying: Error)
    case parsingError(String)
    case rateLimited
    case unknown

    public var errorDescription: String? {
        switch self {
        case .notConfigured:          return "Provider not configured."
        case .invalidCredential:      return "Invalid API key or session."
        case .credentialExpired(let msg):
            return msg
        case .networkError(let e):    return "Network error: \(e.localizedDescription)"
        case .parsingError(let msg):  return "Parse error: \(msg)"
        case .rateLimited:            return "Rate limited. Try again later."
        case .unknown:                return "An unknown error occurred."
        }
    }
}

extension ProviderFetchError {
    var shouldRecoverClaudeOAuthFromKeychain: Bool {
        switch self {
        case .invalidCredential:
            return true
        case .notConfigured, .credentialExpired, .networkError, .parsingError, .rateLimited, .unknown:
            return false
        }
    }

    /// True when the failure means "these credentials no longer work" rather
    /// than "the response did not parse". The browser meter store persists
    /// failures as text, so the kind has to be recoverable from the error
    /// before it is flattened, or a dead session gets reported as a layout
    /// change the user cannot act on.
    var isCredentialFailure: Bool {
        switch self {
        case .credentialExpired, .invalidCredential:
            return true
        case .notConfigured, .networkError, .parsingError, .rateLimited, .unknown:
            return false
        }
    }
}

