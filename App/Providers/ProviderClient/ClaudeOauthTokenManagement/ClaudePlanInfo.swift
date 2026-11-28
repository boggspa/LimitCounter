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

/// One-shot diagnostic — prints the resolved plan info
/// alongside live Fable / Sonnet / Opus usage fields from the
/// /api/oauth/usage response, so we can confirm on any build whether the
/// model-specific meter gate sees what we expect. Fires at most once per
/// process launch to avoid log spam.
final class ClaudeModelLimitDiagnostics: @unchecked Sendable {
    static let shared = ClaudeModelLimitDiagnostics()
    private let lock = NSLock()
    private var logged = false

    func logOnce(plan: ClaudePlanInfo?, fable: ClaudeOAuthWindow?, sonnet: ClaudeOAuthWindow?, opus: ClaudeOAuthWindow?) {
        lock.lock(); defer { lock.unlock() }
        guard !logged else { return }
        logged = true

        let planSummary: String = plan.map { "displayName=\($0.displayName) isMax=\($0.isMax)" } ?? "<nil>"
        let fableSummary = Self.summarize(fable)
        let sonnetSummary = Self.summarize(sonnet)
        let opusSummary = Self.summarize(opus)
        print("[ClaudeOAuth-Diag] plan=\(planSummary) fable=\(fableSummary) sonnetLegacy=\(sonnetSummary) opus=\(opusSummary)")
    }

    private static func summarize(_ window: ClaudeOAuthWindow?) -> String {
        guard let window else { return "<nil>" }
        let util = window.utilization.map { String($0) } ?? "<nil>"
        let resetsAt = window.resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "<nil>"
        return "{utilization=\(util), resets_at=\(resetsAt)}"
    }
}

/// Maps the raw `subscriptionType` / `rateLimitTier` fields out of the
/// `claudeAiOauth` keychain dict into a `ClaudePlanInfo`. Returns nil if
/// the keychain entry doesn't exist or doesn't carry a subscription type
/// (older Claude Code CLI builds) — in which case the caller falls back
/// to the generic "Claude Code" label.
///
/// Important caveat: these fields are baked into the OAuth credential at
/// the moment Claude Code CLI authorized, and Anthropic doesn't refresh
/// them on token rotation. If a user upgrades from Pro to Max but never
/// re-runs `/login` in the CLI, the keychain still reads "pro". The
/// `/api/oauth/usage` response itself is the live source of truth for
/// which model-specific meters actually exist for this token — see
/// `fetchOAuthQuota` for that gate.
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

/// Holds the parsed payload of Claude Code's keychain entry. We carry the raw
/// `claudeAiOauth` dictionary alongside the typed fields so the access-token
/// mirror can retain non-secret metadata (subscriptionType, rateLimitTier,
/// scopes, etc.).
nonisolated struct ClaudeOAuthCredentials {
    let accessToken: String
    let refreshToken: String?
    /// `expiresAt` from the keychain — milliseconds since the Unix epoch.
    let expiresAtMillis: Double?
    let scopes: [String]
    /// Full original `claudeAiOauth` dictionary for round-tripping.
    let rawOAuthDict: [String: Any]

    var expiresAt: Date? {
        guard let ms = expiresAtMillis else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// Returns true when the access token will expire within `buffer`.
    /// Treated as `false` when we have no expiry info (assume still valid; the
    /// API call itself will surface a 401 if it's actually dead).
    func needsRefresh(buffer: TimeInterval) -> Bool {
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(buffer) >= expiresAt
    }

    /// The `claudeAiOauth` dictionary Limit Counter stores in its own keychain
    /// item.
    ///
    /// Every metadata key Claude Code wrote is carried through, but the
    /// refresh token is deliberately dropped. Claude Code owns renewal, so a
    /// second copy of the long-lived secret buys nothing — and leaving one
    /// around is what let an earlier build renew the shared lineage and write
    /// the result back into the CLI's keychain item.
    var mirrorPayload: [String: Any] {
        var dict = rawOAuthDict
        dict["accessToken"] = accessToken
        dict.removeValue(forKey: "refreshToken")
        if let expiresAtMillis {
            // Match Claude Code's storage format: integer milliseconds.
            dict["expiresAt"] = NSNumber(value: Int64(expiresAtMillis))
        }
        return dict
    }

    /// Builds the credential a refresh grant produced, keeping every metadata
    /// key Claude Code stored alongside the tokens (subscriptionType,
    /// rateLimitTier and anything a newer CLI adds) so the item we write back
    /// stays a drop-in replacement for the CLI's own.
    func applyingRefreshedTokens(
        accessToken: String,
        refreshToken: String?,
        expiresAt: Date,
        scopes: [String]?
    ) -> ClaudeOAuthCredentials {
        var raw = rawOAuthDict
        raw["accessToken"] = accessToken
        if let refreshToken {
            raw["refreshToken"] = refreshToken
        }
        let millis = expiresAt.timeIntervalSince1970 * 1000
        raw["expiresAt"] = NSNumber(value: Int64(millis))
        let resolvedScopes = (scopes?.isEmpty == false) ? scopes! : self.scopes
        if !resolvedScopes.isEmpty {
            raw["scopes"] = resolvedScopes
        }
        return ClaudeOAuthCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken ?? self.refreshToken,
            expiresAtMillis: millis,
            scopes: resolvedScopes,
            rawOAuthDict: raw
        )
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

/// Reads a keychain item's access list without touching its secret, so the
/// decision to read it can be taken without risking a prompt.
///
/// Attribute and reference queries, and the access-list calls, never need
/// the decrypt authorization, so none of this can put up a dialog — which is
/// the whole point. The pure evaluator is `access(decryptEntries:…)`, kept
/// free of Security types so it can be tested anywhere.
nonisolated enum ClaudeCodeKeychainAccessInspector {
    static let securityToolPath = "/usr/bin/security"
    static let securityToolPartition = "apple-tool:"

    /// One entry of an item's decrypt ACL, as the evaluator sees it.
    struct DecryptEntry: Equatable, Sendable {
        /// Trusted application paths; `nil` means the entry trusts every
        /// application (`security add-generic-password -A`).
        let applicationPaths: [String]?
        /// The entry's `SecKeychainPromptSelector`. Anything but 0 can demand
        /// the keychain password regardless of who asks.
        let promptSelector: UInt16

        init(applicationPaths: [String]?, promptSelector: UInt16 = 0) {
            self.applicationPaths = applicationPaths
            self.promptSelector = promptSelector
        }
    }

    static func access(
        decryptEntries: [DecryptEntry],
        partitionList: String?,
        inspectionIncomplete: Bool,
        thisAppPaths: [String],
        thisAppTeamIdentifier: String?
    ) -> ClaudeCodeKeychainItemAccess {
        guard !decryptEntries.isEmpty else { return .unknown }

        var securityTool = ClaudeCodeKeychainItemAccess.Verdict.untrusted
        var thisApp = ClaudeCodeKeychainItemAccess.Verdict.untrusted
        for entry in decryptEntries where entry.promptSelector == 0 {
            guard let paths = entry.applicationPaths else {
                securityTool = .trusted
                thisApp = .trusted
                break
            }
            if paths.contains(securityToolPath) {
                securityTool = .trusted
            }
            if paths.contains(where: { thisAppPaths.contains($0) }) {
                thisApp = .trusted
            }
        }

        // Being trusted is not enough: the partition list must name the
        // caller's partition too, or macOS asks for the password anyway.
        if securityTool == .trusted,
           partitionListAllows(partitionList, securityToolPartition) == false {
            securityTool = .untrusted
        }
        if thisApp == .trusted,
           let thisAppTeamIdentifier,
           partitionListAllows(partitionList, "teamid:\(thisAppTeamIdentifier)") == false {
            thisApp = .untrusted
        }

        // A rejection drawn from an incomplete reading is not a rejection.
        if inspectionIncomplete {
            if securityTool == .untrusted { securityTool = .unknown }
            if thisApp == .untrusted { thisApp = .unknown }
        }
        return ClaudeCodeKeychainItemAccess(securityTool: securityTool, thisApp: thisApp)
    }

    /// Whether a partition list names a partition. `nil` when the text is not
    /// recognisably a partition list (older items have none at all), in which
    /// case it must not be allowed to veto anything.
    static func partitionListAllows(_ partitionList: String?, _ partition: String) -> Bool? {
        guard let partitionList = partitionList.map(decodedPartitionList),
              looksLikePartitionList(partitionList) else { return nil }
        return partitionList.contains(partition)
    }

    /// The partition ACL's description as macOS hands it over: the hex
    /// encoding of a property list such as
    /// `<dict><key>Partitions</key><array><string>apple-tool:</string>…`,
    /// which is also what `security dump-keychain -a` prints. Verified on
    /// macOS 26 against Claude Code's item. Anything that is not wholly hex is
    /// returned as it came, so a future plain-text rendering still works.
    static func decodedPartitionList(_ text: String) -> String {
        guard text.count >= 2, text.allSatisfy(\.isHexDigit),
              let data = ClaudeCodeSecurityToolReader.hexDecoded(text),
              let decoded = String(data: data, encoding: .utf8) else {
            return text
        }
        return decoded
    }

    static func looksLikePartitionList(_ text: String) -> Bool {
        ["apple:", "apple-tool:", "teamid:", "cdhash:", "Partitions"].contains { text.contains($0) }
    }

    #if os(macOS)
    static func inspect(service: String, account: String) -> ClaudeCodeKeychainItemInspection {
        var query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrService as String:      service,
            kSecAttrAccount as String:      account,
            kSecMatchLimit as String:       kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecReturnRef as String:        true
        ]
        ClaudeCodeKeychainNoUIQuery.apply(to: &query)

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
        guard let attributes = result as? [String: Any],
              let reference = attributes[kSecValueRef as String] else {
            return .found(.unknown)
        }
        let item = unsafeDowncast(reference as AnyObject, to: SecKeychainItem.self)
        return .found(accessList(of: item))
    }

    private typealias CopyAccessFunction = @convention(c) (
        SecKeychainItem,
        UnsafeMutablePointer<Unmanaged<SecAccess>?>
    ) -> OSStatus
    private typealias CopyMatchingACLListFunction = @convention(c) (
        SecAccess,
        CFTypeRef
    ) -> Unmanaged<CFArray>?
    private typealias ACLCopyContentsFunction = @convention(c) (
        SecACL,
        UnsafeMutablePointer<Unmanaged<CFArray>?>,
        UnsafeMutablePointer<Unmanaged<CFString>?>,
        UnsafeMutablePointer<SecKeychainPromptSelector>
    ) -> OSStatus
    private typealias TrustedApplicationCopyDataFunction = @convention(c) (
        SecTrustedApplication,
        UnsafeMutablePointer<Unmanaged<CFData>?>
    ) -> OSStatus

    private static func accessList(of item: SecKeychainItem) -> ClaudeCodeKeychainItemAccess {
        guard let copyAccess = SecurityFrameworkSymbols.function(
                  "SecKeychainItemCopyAccess", as: CopyAccessFunction.self),
              let copyMatchingACLs = SecurityFrameworkSymbols.function(
                  "SecAccessCopyMatchingACLList", as: CopyMatchingACLListFunction.self),
              let copyContents = SecurityFrameworkSymbols.function(
                  "SecACLCopyContents", as: ACLCopyContentsFunction.self),
              let copyApplicationData = SecurityFrameworkSymbols.function(
                  "SecTrustedApplicationCopyData", as: TrustedApplicationCopyDataFunction.self) else {
            return .unknown
        }

        var accessReference: Unmanaged<SecAccess>?
        guard copyAccess(item, &accessReference) == errSecSuccess,
              let accessObject = accessReference?.takeRetainedValue() else {
            return .unknown
        }

        var incomplete = false
        var entries: [DecryptEntry] = []
        if let decryptACLs = copyMatchingACLs(accessObject, kSecACLAuthorizationDecrypt)?.takeRetainedValue() as? [SecACL] {
            for acl in decryptACLs {
                var applications: Unmanaged<CFArray>?
                var description: Unmanaged<CFString>?
                var selector = SecKeychainPromptSelector()
                guard copyContents(acl, &applications, &description, &selector) == errSecSuccess else {
                    incomplete = true
                    continue
                }
                _ = description?.takeRetainedValue()
                guard let applicationList = applications?.takeRetainedValue() else {
                    entries.append(DecryptEntry(applicationPaths: nil, promptSelector: selector.rawValue))
                    continue
                }
                guard let trustedApplications = applicationList as? [SecTrustedApplication] else {
                    incomplete = true
                    continue
                }
                var paths: [String] = []
                for application in trustedApplications {
                    var dataReference: Unmanaged<CFData>?
                    guard copyApplicationData(application, &dataReference) == errSecSuccess,
                          let data = dataReference?.takeRetainedValue() as Data?,
                          let path = String(data: data, encoding: .utf8) else {
                        incomplete = true
                        continue
                    }
                    paths.append(path.trimmingCharacters(in: CharacterSet(charactersIn: "\0")))
                }
                entries.append(DecryptEntry(applicationPaths: paths, promptSelector: selector.rawValue))
            }
        } else {
            incomplete = true
        }

        var partitionList: String?
        if let partitionAuthorization = SecurityFrameworkSymbols.constant("kSecACLAuthorizationPartitionID"),
           let partitionACLs = copyMatchingACLs(accessObject, partitionAuthorization as CFString)?.takeRetainedValue() as? [SecACL],
           let partitionACL = partitionACLs.first {
            var applications: Unmanaged<CFArray>?
            var description: Unmanaged<CFString>?
            var selector = SecKeychainPromptSelector()
            if copyContents(partitionACL, &applications, &description, &selector) == errSecSuccess {
                _ = applications?.takeRetainedValue()
                if let text = description?.takeRetainedValue() {
                    partitionList = text as String
                }
            }
        }

        return Self.access(
            decryptEntries: entries,
            partitionList: partitionList,
            inspectionIncomplete: incomplete,
            thisAppPaths: thisAppPaths,
            thisAppTeamIdentifier: thisAppTeamIdentifier
        )
    }

    /// The spellings macOS may have stored for this app in an access list:
    /// the bundle for an app, the executable for anything else.
    private static let thisAppPaths: [String] = {
        var paths: [String] = []
        for url in [Bundle.main.bundleURL, Bundle.main.executableURL].compactMap({ $0 }) {
            for spelling in [url.standardizedFileURL.resolvingSymlinksInPath().path, url.path] where !paths.contains(spelling) {
                paths.append(spelling)
            }
        }
        return paths
    }()

    /// The Team ID this build is signed with — the partition macOS files an
    /// "Always Allow" for this app under.
    private static let thisAppTeamIdentifier: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
                  staticCode,
                  SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)),
                  &information
              ) == errSecSuccess,
              let dictionary = information as? [String: Any] else {
            return nil
        }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }()
    #else
    static func inspect(service: String, account: String) -> ClaudeCodeKeychainItemInspection {
        .found(.unknown)
    }
    #endif
}

/// How Claude Code's credential was, or could be, read.
nonisolated enum ClaudeCodeKeychainReadRoute: Equatable, Sendable {
    /// `/usr/bin/security find-generic-password`, the way Claude Code itself
    /// reads the item. Never prompts, because the tool is the item's creator
    /// and every rewrite keeps trusting it.
    case securityTool
    /// `SecItemCopyMatching` flagged non-interactive: it fails instead of
    /// prompting.
    case inProcessSilent
    /// `SecItemCopyMatching` allowed to prompt. Only on an explicit refresh,
    /// and only when nothing silent could work.
    case inProcessInteractive
    /// `<config dir>/.credentials.json`, which the CLI writes only when its
    /// keychain write failed.
    case plaintextFile

    var logName: String {
        switch self {
        case .securityTool:         return "/usr/bin/security"
        case .inProcessSilent:      return "a silent in-process read"
        case .inProcessInteractive: return "an in-process read that may ask for authorization"
        case .plaintextFile:        return "the CLI's plaintext fallback file"
        }
    }
}

/// Which reads to attempt, in order, given what the item's access list says.
///
/// The `security` tool comes first whenever the item trusts it, which is the
/// normal state of a Claude Code item: that read works across every renewal
/// and never asks. A silent in-process read follows while macOS still trusts
/// this app. A prompting read is the last resort and only exists on an
/// explicit refresh, so background refreshes can never put up the dialog —
/// a background cycle that finds nothing silent simply leaves the meters on
/// the cached reading and says what to do.
nonisolated enum ClaudeCodeKeychainReadPlanner {
    static func routes(
        for access: ClaudeCodeKeychainItemAccess,
        allowsInteraction: Bool
    ) -> [ClaudeCodeKeychainReadRoute] {
        var routes: [ClaudeCodeKeychainReadRoute] = []
        if access.securityTool == .trusted {
            routes.append(.securityTool)
        }
        if access.thisApp == .trusted {
            routes.append(.inProcessSilent)
        }
        if allowsInteraction {
            routes.append(.inProcessInteractive)
        }
        return routes
    }
}
