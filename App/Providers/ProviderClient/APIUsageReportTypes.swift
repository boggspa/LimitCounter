import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - APIUsageReportProvider

enum APIUsageReportProvider: String, CaseIterable, Hashable {
    case anthropic
    case openai

    var vendorName: String { self == .anthropic ? "Anthropic" : "OpenAI" }
    /// The Usage Credits row suffix: "Claude · Console API", "Codex · OpenAI API".
    var reportLabel: String { self == .anthropic ? "Console API" : "OpenAI API" }
    var keyName: String { self == .anthropic ? "Anthropic Admin API key" : "OpenAI admin API key" }
}


// MARK: - APIUsageReportFailure

enum APIUsageReportFailure: Error, Equatable {
    case unauthorized(Int)
    case rateLimited
    case http(Int)
    case network
    case parse

    func message(for provider: APIUsageReportProvider) -> String {
        switch self {
        case .unauthorized(let status):
            return "\(provider.vendorName) rejected the key (HTTP \(status)). API usage needs an organisation admin key or equivalent Admin API credential; a workspace key cannot read costs."
        case .rateLimited:
            return "\(provider.vendorName) rate-limited the usage report. Limit Counter will retry later."
        case .http(let status):
            return "\(provider.vendorName) usage report returned HTTP \(status)."
        case .network:
            return "\(provider.vendorName) usage report could not be reached."
        case .parse:
            return "\(provider.vendorName) usage report could not be read; the figure is withheld rather than guessed."
        }
    }
}

