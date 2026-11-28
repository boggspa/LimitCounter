import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Kimi Code Provider Client

/// A Kimi Code deployment: where its OAuth tokens are renewed, where its
/// coding API lives, and the CLI credential slot that holds its sign-in.
///
/// Kimi Code 2.1 keeps one sign-in per deployment. The mainland-China service
/// (kimi.com) keeps the original `credentials/kimi-code.json`; any other,
/// including the global kimi.ai service, gets `kimi-code-env-<hash>.json`.
// MARK: - KimiRefreshWarnings

/// Holds the reason the last Kimi snapshot was written without one of its
/// sources, until the sync coordinator collects it.
actor KimiRefreshWarnings {
    private var warning: String?

    func set(_ warning: String?) {
        self.warning = warning
    }

    func take() -> String? {
        defer { warning = nil }
        return warning
    }
}

/// Waits a bounded time for a source without cancelling it.
nonisolated enum KimiSourceWait {
    /// `task`'s value, or `nil` once `seconds` pass first. The task is left
    /// running either way.
    static func value<T>(of task: Task<T, Never>, within seconds: TimeInterval) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let gate = KimiResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                gate.resume(nil)
            }
            Task {
                let value = await task.value
                gate.resume(value)
                timer.cancel()
            }
        }
    }
}

nonisolated final class KimiResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// Kimi refresh logging. `print` goes nowhere once the app is launched from
/// Finder, so each source's outcome is logged here instead. Read it back with:
///
///     log show --last 1h --predicate 'subsystem == "com.chrisizatt.LLMUsageCounter" AND category == "kimi"'
///
/// Never pass token material to these: messages are logged `.public`.
/// Response bodies are only ever logged through `redactedShape`, which keeps
/// key names and value types and drops every value.
nonisolated enum KimiLog {
    private static let logger = Logger(
        subsystem: "com.chrisizatt.LLMUsageCounter",
        category: "kimi"
    )

    static func info(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }

    /// An error as the card and the log show it, without request details.
    static func describe(_ error: Error) -> String {
        if let fetchError = error as? ProviderFetchError {
            if case .networkError(let underlying) = fetchError {
                let nsError = underlying as NSError
                return "Network error: \(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))."
            }
            return fetchError.errorDescription ?? "\(fetchError)"
        }
        let nsError = error as NSError
        return "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))."
    }

    /// A JSON body's structure with every value replaced by its type, e.g.
    /// `{usages:[{limits:[{detail:{limit:string}}],scope:string}]}`.
    static func redactedShape(of data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return "not JSON (\(data.count) bytes)"
        }
        return shape(of: object, depth: 0)
    }

    private static func shape(of value: Any, depth: Int) -> String {
        guard depth < 6 else { return "..." }
        switch value {
        case let dictionary as [String: Any]:
            let fields = dictionary.keys.sorted().map { "\($0):\(shape(of: dictionary[$0]!, depth: depth + 1))" }
            return "{\(fields.joined(separator: ","))}"
        case let array as [Any]:
            guard let first = array.first else { return "[]" }
            return "[\(array.count)x\(shape(of: first, depth: depth + 1))]"
        case is String:
            return "string"
        case let number as NSNumber:
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number"
        case is NSNull:
            return "null"
        default:
            return "?"
        }
    }
}


nonisolated struct KimiAuthorization {
    let accessToken: String
    /// The deployment a CLI sign-in belongs to; `nil` for a Console API key.
    let environment: KimiCodeEnvironment?
}

extension ProviderCredential {
    var kimiBookmarkData: Data? {
        if let bookmarkData {
            return bookmarkData
        }
        guard let bookmarkBase64 = extraFields?["bookmarkData"] else {
            return nil
        }
        return Data(base64Encoded: bookmarkBase64)
    }
}

nonisolated struct KimiOAuthFileAccess {
    /// The folder or file the user granted, for `KimiCodeSignIn.locate`.
    let selectedURL: URL
    let scopeURL: URL
}

nonisolated struct KimiOAuthFile: Decodable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: TimeInterval
    let expiresIn: TimeInterval?
    let scope: String?
    let tokenType: String?

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case expiresIn = "expires_in"
        case scope
        case tokenType = "token_type"
    }
}

nonisolated struct KimiOAuthRefreshResponse: Decodable {
    let accessToken: String
    let refreshToken: String
    let expiresIn: TimeInterval
    let scope: String?
    let tokenType: String?

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case scope
        case tokenType = "token_type"
    }
}

nonisolated enum KimiOAuthRefreshFailure: Error {
    case rejected
}
