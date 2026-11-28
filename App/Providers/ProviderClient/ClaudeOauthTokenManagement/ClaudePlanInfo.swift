import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Token Management

/// Resolved Claude subscription tier, preferably derived from the live OAuth
/// profile and backed by the mirrored keychain metadata when profile lookup
/// is unavailable.
// MARK: - ClaudePlanInfo
nonisolated struct ClaudePlanInfo: Equatable {
    /// Human-readable label for the card subtitle (e.g. "Pro", "Max x20").
    let displayName: String
    /// True for any flavour of Max plan — gates Max-only supplemental meters.
    let isMax: Bool
}

nonisolated enum ClaudePlanResolver {
    static func resolve(
        subscriptionType: String?,
        rateLimitTier: String?,
        organizationType: String? = nil
    ) -> ClaudePlanInfo? {
        let subscription = normalized(subscriptionType)
        let tier = normalized(rateLimitTier)
        let organization = normalized(organizationType)
        let combined = [subscription, tier, organization]
            .compactMap { $0 }
            .joined(separator: " ")

        guard !combined.isEmpty else { return nil }

        if combined.contains("max") {
            if combined.contains("20") {
                return ClaudePlanInfo(displayName: "Max x20", isMax: true)
            }
            if combined.contains("5") {
                return ClaudePlanInfo(displayName: "Max x5", isMax: true)
            }
            return ClaudePlanInfo(displayName: "Max", isMax: true)
        }

        if combined.contains("pro") {
            return ClaudePlanInfo(displayName: "Pro", isMax: false)
        }

        if combined.contains("team") {
            return ClaudePlanInfo(displayName: "Team", isMax: false)
        }

        if combined.contains("enterprise") {
            return ClaudePlanInfo(displayName: "Enterprise", isMax: false)
        }

        guard let fallback = subscription ?? organization ?? tier else {
            return nil
        }
        let displayName = fallback
            .replacingOccurrences(of: "claude_", with: "")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
        return ClaudePlanInfo(displayName: displayName, isMax: false)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}


nonisolated func resolveClaudePlanInfo(
    allowKeychainLookup: Bool,
    store: ClaudeKeychainStore
) -> ClaudePlanInfo? {
    guard allowKeychainLookup,
          let creds = store.readBackup() else {
        return nil
    }
    let raw = creds.rawOAuthDict

    return ClaudePlanResolver.resolve(
        subscriptionType: raw["subscriptionType"] as? String,
        rateLimitTier: raw["rateLimitTier"] as? String
    )
}

/// Claude OAuth lifecycle logging.
///
/// `print` goes nowhere once the app is launched from Finder, which is exactly
/// the situation where credential renewal fails, so these paths log through
/// OSLog instead. Read them back with:
///
///     log show --last 1d --predicate 'subsystem == "com.chrisizatt.LLMUsageCounter"'
///
/// Never pass token material to these — messages are logged `.public` so they
/// survive redaction.
nonisolated enum ClaudeOAuthLog {
    private static let logger = Logger(
        subsystem: "com.chrisizatt.LLMUsageCounter",
        category: "claude-oauth"
    )

    static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        print("[ClaudeOAuth] \(message)")
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        print("[ClaudeOAuth] \(message)")
    }
}


enum ClaudeOAuthCredentialPolicy {
    static let keychainAccessEnabledKey = "claudeKeychainOAuthEnabled"

    static func isClaudeCodeKeychainFallbackEnabled(in credentials: ProviderCredential?) -> Bool {
        isClaudeCodeKeychainFallbackEnabled(extraFields: credentials?.extraFields)
    }

    static func isClaudeCodeKeychainFallbackEnabled(extraFields: [String: String]?) -> Bool {
        guard let rawValue = extraFields?[keychainAccessEnabledKey] else {
            return false
        }

        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "enabled":
            return true
        default:
            return false
        }
    }

    static func setClaudeCodeKeychainFallbackEnabled(_ enabled: Bool, in extraFields: inout [String: String]) {
        if enabled {
            extraFields[keychainAccessEnabledKey] = "true"
        } else {
            extraFields.removeValue(forKey: keychainAccessEnabledKey)
        }
    }

    static func allowsClaudeCodeKeychainAccess(enabled: Bool, userInitiated: Bool) -> Bool {
        enabled
    }

    static func makeClaudeCodeKeychainReadBudget(
        enabled: Bool,
        userInitiated: Bool
    ) -> ClaudeCodeKeychainReadBudget? {
        guard allowsClaudeCodeKeychainAccess(
            enabled: enabled,
            userInitiated: userInitiated
        ) else {
            return nil
        }
        return ClaudeCodeKeychainReadBudget(allowsInteraction: userInitiated)
    }
}

/// A refresh-cycle-scoped, one-shot capability for reading another app's
/// Keychain item. Every path to Claude Code's item must claim this budget
/// before touching it.
nonisolated final class ClaudeCodeKeychainReadBudget: @unchecked Sendable {
    /// Whether a read may put up the macOS authorization dialog. Only an
    /// explicit refresh gets this; background reads never prompt.
    let allowsInteraction: Bool
    private let lock = NSLock()
    private var isAvailable = true

    init(allowsInteraction: Bool = false) {
        self.allowsInteraction = allowsInteraction
    }

    func claimRead() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard isAvailable else { return false }
        isAvailable = false
        return true
    }
}

/// Security.framework's legacy login-keychain API, resolved at runtime.
///
/// `SecKeychainItemCopyAccess` and friends are deprecated in the headers, but
/// they are still the only way to read a login-keychain item's access list,
/// and `kSecUseAuthenticationUIFail` is still the only flag that makes a
/// legacy read fail instead of prompting. Resolving them with `dlsym` keeps
/// the build free of deprecation warnings and keeps every such use in one
/// place. CodexBar takes the same route for the same calls.
nonisolated enum SecurityFrameworkSymbols {
    private nonisolated(unsafe) static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/Frameworks/Security.framework/Security",
        RTLD_NOW
    )

    static func function<T>(_ name: String, as _: T.Type) -> T? {
        guard let handle, let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    /// The value of a `CFStringRef` constant such as `kSecUseAuthenticationUIFail`.
    static func constant(_ name: String) -> String? {
        guard let handle, let symbol = dlsym(handle, name) else { return nil }
        let pointer = symbol.assumingMemoryBound(to: CFString?.self)
        guard let value = pointer.pointee else { return nil }
        return value as String
    }
}

/// Marks a Security.framework query as one that must never put up the login
/// keychain's "wants to access key" dialog.
///
/// `LAContext.interactionNotAllowed` is the documented switch, but on the
/// file-based login keychain it does not stop the legacy ACL prompt by
/// itself. The explicit `kSecUseAuthenticationUIFail` policy does: the read
/// then fails with `errSecInteractionNotAllowed` instead of asking. CodexBar
/// sets both for this very item, after shipping prompt storms with only the
/// first, and so does this. The constant's value has been `u_AuthUIF` since
/// it was introduced, so that spelling is the fallback should the symbol
/// ever go missing.
nonisolated enum ClaudeCodeKeychainNoUIQuery {
    static let authenticationUIFailPolicy: String =
        SecurityFrameworkSymbols.constant("kSecUseAuthenticationUIFail") ?? "u_AuthUIF"

    static func apply(to query: inout [String: Any]) {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query[kSecUseAuthenticationUI as String] = authenticationUIFailPolicy as CFString
    }
}

/// What Claude Code's keychain item says about who may read it without a
/// prompt.
///
/// macOS consults two lists before it hands a login-keychain item's secret to
/// a process: the item's decrypt ACL (which executables are trusted) and its
/// partition list (which code-signing partitions — `apple-tool:`, `apple:`,
/// `teamid:…` — may use that trust without a password). Claude Code writes
/// the item with `security add-generic-password -U`, so `/usr/bin/security`
/// is trusted and the partition list is `apple-tool:`. The same rewrite, which
/// happens at every token renewal, drops the `teamid:` entry that "Always
/// Allow" added for Limit Counter — which is why that grant stopped counting a
/// few hours later and macOS asked again.
nonisolated struct ClaudeCodeKeychainItemAccess: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        case trusted
        case untrusted
        case unknown
    }

    /// Whether `/usr/bin/security` may read the item without a prompt.
    var securityTool: Verdict
    /// Whether this app may read the item in-process without a prompt.
    var thisApp: Verdict

    static let unknown = ClaudeCodeKeychainItemAccess(securityTool: .unknown, thisApp: .unknown)
}

nonisolated enum ClaudeCodeKeychainItemInspection: Equatable, Sendable {
    case notFound
    case found(ClaudeCodeKeychainItemAccess)
    case failed(OSStatus)
}



