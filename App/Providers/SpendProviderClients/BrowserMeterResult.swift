import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - BrowserMeterResult

nonisolated struct BrowserMeterResult<Value: Codable & Sendable>: Sendable {
    let value: Value?
    let fetchedAt: Date?
    let failure: String?
    /// Whether `failure` was a rejected credential rather than a page that
    /// loaded but did not parse. The store persists failures as text, so the
    /// kind has to travel with it or every session problem gets reported as a
    /// parse error.
    let failureIsCredential: Bool

    var sourceDescription: String {
        guard let fetchedAt else { return failure ?? "Browser reading unavailable" }
        let stamp = ISO8601DateFormatter().string(from: fetchedAt)
        return failure.map { "Last browser reading \(stamp). \($0)" } ?? "Browser reading \(stamp)"
    }

    /// The stored failure, re-thrown as the kind of error it actually was.
    /// A rejected session has to reach the user as a credential problem so the
    /// card asks them to reconnect; labelling it a parse error implies the page
    /// layout changed and there is nothing to do but wait.
    var failureError: ProviderFetchError? {
        guard let failure else { return nil }
        if failureIsCredential { return ProviderFetchError.credentialExpired(failure) }
        // `failure` holds a localized description, so a parsing error already
        // carries the prefix and wrapping it again would read
        // "Parse error: Parse error: …".
        let prefix = "Parse error: "
        return ProviderFetchError.parsingError(
            failure.hasPrefix(prefix) ? String(failure.dropFirst(prefix.count)) : failure
        )
    }
}

