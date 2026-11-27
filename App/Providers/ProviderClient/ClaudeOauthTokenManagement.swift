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
private final class ClaudeModelLimitDiagnostics: @unchecked Sendable {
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
private nonisolated func resolveClaudePlanInfo(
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

/// Reads Claude Code's keychain item the way Claude Code reads it: by asking
/// macOS's `security` tool.
///
/// Verified against the CLI (2.1.295): it writes the item with
/// `security add-generic-password -U -a <user> -s <service> -X <hex>` and
/// reads it with `security find-generic-password -a <user> -w -s <service>`.
/// Neither passes `-T`, so the item's access list trusts exactly one
/// executable, `/usr/bin/security`, and its partition list is `apple-tool:`.
/// Running the same tool therefore reads the item without a prompt, from any
/// process, however often the CLI rewrites it. The tool is only ever run
/// after `ClaudeCodeKeychainAccessInspector` has confirmed that trust, and it
/// is stopped if it does not answer in time, so it cannot hang a refresh.
nonisolated enum ClaudeCodeSecurityToolReader {
    static let executablePath = ClaudeCodeKeychainAccessInspector.securityToolPath
    static let timeout: TimeInterval = 5

    enum Outcome: Equatable, Sendable {
        case payload(Data)
        case itemNotFound
        case failed(String)
    }

    struct CommandResult: Sendable {
        let launchError: String?
        let timedOut: Bool
        let status: Int32
        let stdout: Data
        let stderr: Data
        let durationMilliseconds: Int
    }

    /// Claude Code's own argument order, so the two reads are the same request.
    static func arguments(service: String, account: String) -> [String] {
        ["find-generic-password", "-a", account, "-w", "-s", service]
    }

    /// The tool finds the login keychain from `HOME`. Inside the App Sandbox
    /// that is the container, so the real home is handed over — the one
    /// Claude Code runs with.
    static func environment(inheriting base: [String: String], homeDirectory: String) -> [String: String] {
        var environment = base
        environment["HOME"] = homeDirectory
        return environment
    }

    /// `-w` prints the secret followed by a newline — as text when every byte
    /// is printable, otherwise as `0x<hex>` with a quoted rendering after it.
    /// Claude Code's JSON is text; the hex form is handled for completeness.
    static func payload(fromOutput output: Data) -> Data? {
        var trimmed = output
        while let last = trimmed.last, last == 0x0A || last == 0x0D {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }
        if Array(trimmed.prefix(2)) == [0x30, 0x78] {
            let text = String(decoding: trimmed, as: UTF8.self)
            let hex = text.dropFirst(2).prefix { $0.isHexDigit }
            if let decoded = hexDecoded(hex) {
                return decoded
            }
        }
        return trimmed
    }

    static func hexDecoded<S: StringProtocol>(_ hex: S) -> Data? {
        let characters = Array(hex)
        guard !characters.isEmpty, characters.count % 2 == 0 else { return nil }
        var data = Data(capacity: characters.count / 2)
        var index = 0
        while index < characters.count {
            guard let byte = UInt8(String(characters[index...index + 1]), radix: 16) else { return nil }
            data.append(byte)
            index += 2
        }
        return data
    }

    /// `security` exits with the low byte of the `OSStatus` it hit.
    static func outcome(from result: CommandResult) -> Outcome {
        if let launchError = result.launchError {
            return .failed("could not launch \(executablePath): \(launchError)")
        }
        if result.timedOut {
            return .failed("\(executablePath) did not answer within \(Int(timeout)) s and was stopped")
        }
        switch result.status {
        case 0:
            guard let payload = payload(fromOutput: result.stdout) else {
                return .failed("\(executablePath) returned an empty item")
            }
            return .payload(payload)
        case 44:
            return .itemNotFound
        default:
            let detail = String(decoding: result.stderr.prefix(240), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = detail.isEmpty ? "" : ": \(detail)"
            return .failed("\(executablePath) exited \(result.status)\(exitStatusMeaning(result.status))\(suffix)")
        }
    }

    static func exitStatusMeaning(_ status: Int32) -> String {
        switch status {
        case 36:  return " (user interaction is not allowed)"
        case 51:  return " (authorization failed)"
        case 128: return " (the request was cancelled)"
        default:  return ""
        }
    }

    #if os(macOS)
    static func read(service: String, account: String) async -> Outcome {
        let arguments = arguments(service: service, account: account)
        let environment = environment(
            inheriting: ProcessInfo.processInfo.environment,
            homeDirectory: ClaudeConfigDirKeychain.realHomeDirectory()
        )
        let result = await run(arguments: arguments, environment: environment)
        let verdict = outcome(from: result)
        if case .payload = verdict {
            ClaudeOAuthLog.info("Read Claude Code's credential through \(executablePath) in \(result.durationMilliseconds) ms")
        }
        return verdict
    }

    private static func run(arguments: [String], environment: [String: String]) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(arguments: arguments, environment: environment))
            }
        }
    }

    private static func runBlocking(arguments: [String], environment: [String: String]) -> CommandResult {
        let started = DispatchTime.now()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = standardOutput
        process.standardError = standardError

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return CommandResult(
                launchError: error.localizedDescription,
                timedOut: false,
                status: -1,
                stdout: Data(),
                stderr: Data(),
                durationMilliseconds: 0
            )
        }

        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 0.5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 0.5)
            }
        }
        let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = standardError.fileHandleForReading.readDataToEndOfFile()
        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
        return CommandResult(
            launchError: nil,
            timedOut: timedOut,
            status: process.isRunning ? -1 : process.terminationStatus,
            stdout: output,
            stderr: errorOutput,
            durationMilliseconds: elapsed
        )
    }
    #else
    static func read(service: String, account: String) async -> Outcome {
        .failed("\(executablePath) is only available on macOS")
    }
    #endif
}

/// Where the Antigravity CLI keeps its sign-in.
///
/// Older CLIs wrote it to `antigravity-oauth-token` in their data folder. The
/// 1.5 line keeps the default profile's sign-in in the macOS Keychain instead
/// (service `gemini`, account `antigravity`, through go-keyring) and the file
/// is gone, while a profile run with another `HOME` still writes the file.
/// The Keychain item belongs to the default profile only, so it is never
/// offered for any other folder: a second account's card must not quietly
/// show the main account's quota.
nonisolated enum AntigravityCLISignIn {
    static let tokenFileName = "antigravity-oauth-token"
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"

    /// `~/.gemini/antigravity-cli`, the folder whose sign-in lives in the
    /// Keychain.
    static func isDefaultCLIFolder(_ root: URL, homeDirectory: String) -> Bool {
        let defaultRoot = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-cli", isDirectory: true)
        return normalizedPath(root) == normalizedPath(defaultRoot)
    }

    /// Whether a granted folder can provide a sign-in: its own token file, or
    /// the Keychain for the default folder.
    static func folderProvidesSignIn(_ root: URL, homeDirectory: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(tokenFileName).path)
            || isDefaultCLIFolder(root, homeDirectory: homeDirectory)
    }

    /// go-keyring stores `go-keyring-base64:<base64>` (or, from older
    /// versions, `go-keyring-encoded:<hex>`); plain JSON is accepted too.
    static func sessionData(fromKeychainPayload payload: Data) -> Data? {
        guard let text = String(data: payload, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        let base64Prefix = "go-keyring-base64:"
        let hexPrefix = "go-keyring-encoded:"
        if text.hasPrefix(base64Prefix) {
            return Data(base64Encoded: String(text.dropFirst(base64Prefix.count)))
        }
        if text.hasPrefix(hexPrefix) {
            return ClaudeCodeSecurityToolReader.hexDecoded(text.dropFirst(hexPrefix.count))
        }
        if text.hasPrefix("{") {
            return Data(text.utf8)
        }
        return nil
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// Reads the two keychain entries we treat as token stores:
///   1. Claude Code CLI's own entry  (service "Claude Code-credentials")
///   2. Our backup entry             (service "...ClaudeOAuthMirror")
///
/// Limit Counter only ever *reads* entry 1, and only writes entry 2. That
/// asymmetry is load-bearing: a cross-app write to Claude Code's item resets
/// its keychain grant, and the CLI reads that item by shelling out to
/// `security find-generic-password` several times a minute — so every one of
/// those reads then puts up a "security wants to access key" password prompt
/// until the user runs /login and the CLI recreates the item.
/// How Claude Code names its keychain item for a given config directory.
///
/// Verified against the CLI (2.1.280): the service is `Claude Code-credentials`
/// when `CLAUDE_CONFIG_DIR` is unset, and `Claude Code-credentials-<h>` when
/// it is set, where `<h>` is the first eight hex characters of the SHA-256 of
/// the directory string (NFC-normalised). The account is always the login
/// user name. This is what lets a second config folder be a second account.
nonisolated enum ClaudeConfigDirKeychain {
    static let baseService = "Claude Code-credentials"

    static func serviceName(forConfigDir configDir: String) -> String {
        "\(baseService)-\(hashSuffix(for: configDir))"
    }

    static func hashSuffix(for configDir: String) -> String {
        let normalized = configDir.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(8))
    }

    /// The item names worth trying for a config folder, best guess first.
    ///
    /// The CLI hashes the environment variable's exact text, which the app
    /// never sees; it sees the folder the user granted. A trailing slash or a
    /// symlinked home changes the hash, so a couple of spellings are tried.
    /// The default folder (`~/.claude`) reads the bare item first, because
    /// that is what an unset `CLAUDE_CONFIG_DIR` produces, and the hashed one
    /// second for shells that export the default path explicitly.
    static func serviceNameCandidates(forConfigDir configDir: String?, defaultConfigDir: String) -> [String] {
        let trimmed = configDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = trimmed.isEmpty ? defaultConfigDir : trimmed
        let spellings = pathSpellings(path)
        let hashed = spellings.map(serviceName(forConfigDir:))
        if pathSpellings(defaultConfigDir).contains(where: { spellings.contains($0) }) {
            return [baseService] + hashed
        }
        return hashed
    }

    /// Whether Claude Code has rewritten its item since Limit Counter copied
    /// it.
    ///
    /// Verified against the CLI (2.1.282): every renewal and every `/login`,
    /// including one to a different account, rewrites the item with
    /// `security add-generic-password -U`, and `/logout` deletes it. So a
    /// newer modification date means our copy may be stale, or not even the
    /// same account. Keychain dates resolve to whole seconds and the copy is
    /// only ever taken after the CLI's write, so an equal date is our copy of
    /// that write. Without both dates there is nothing to compare.
    static func claudeCodeRewroteItem(claudeCodeModifiedAt: Date?, copyModifiedAt: Date?) -> Bool {
        guard let claudeCodeModifiedAt, let copyModifiedAt else { return false }
        return claudeCodeModifiedAt > copyModifiedAt
    }

    /// The user's real home folder. Inside the App Sandbox `NSHomeDirectory()`
    /// is the container, and Claude Code's folders and keychain live outside.
    static func realHomeDirectory() -> String {
        let homePath = NSHomeDirectory()
        if let range = homePath.range(of: "/Library/Containers/") {
            return String(homePath[..<range.lowerBound])
        }
        return homePath
    }

    private static func pathSpellings(_ path: String) -> [String] {
        var seen: [String] = []
        let withoutSlash = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let realHome = realHomeDirectory()
        for candidate in [withoutSlash, withoutSlash + "/"] {
            for spelled in [candidate, candidate.replacingOccurrences(of: realHome, with: "~")] where !seen.contains(spelled) {
                seen.append(spelled)
            }
        }
        return seen
    }

    /// The command that runs Claude Code as one account. The CLI renews only
    /// the item for the `CLAUDE_CONFIG_DIR` it runs with, so a bare `claude`
    /// never renews a second account's sign-in. The folder is written from
    /// `~` where it can be: the shell expands it to the same text the item's
    /// hash was taken over.
    static func cliCommand(forConfigDir configDir: String?, defaultConfigDir: String) -> String {
        let trimmed = configDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let spellings = pathSpellings(trimmed)
        guard !trimmed.isEmpty,
              !pathSpellings(defaultConfigDir).contains(where: { spellings.contains($0) }) else {
            return "claude"
        }
        let path = trimmed.hasSuffix("/") && trimmed.count > 1 ? String(trimmed.dropLast()) : trimmed
        let fromHome = spellings.first { $0.hasPrefix("~/") && !$0.hasSuffix("/") } ?? path
        let written = fromHome.contains(where: \.isWhitespace) ? "\"\(path)\"" : fromHome
        return "CLAUDE_CONFIG_DIR=\(written) claude"
    }

    /// Renews an account's sign-in without a model call: `/usage` is a local
    /// command that needs a valid token, so the CLI renews one first.
    static func renewCommand(forConfigDir configDir: String?, defaultConfigDir: String) -> String {
        cliCommand(forConfigDir: configDir, defaultConfigDir: defaultConfigDir) + " -p /usage"
    }
}

/// What one attempt to read Claude Code's credential produced.
nonisolated enum ClaudeCodeKeychainReadOutcome: Equatable, Sendable {
    /// The item's JSON payload and the route that produced it.
    case payload(Data, via: ClaudeCodeKeychainReadRoute, service: String)
    /// The item exists, but macOS will not hand it over without asking, and
    /// this cycle was not allowed to ask.
    case needsUserApproval(service: String)
    /// No item under any candidate name, and no plaintext fallback.
    case unavailable
}

/// Reads the two keychain entries one Claude account treats as token stores:
///   1. Claude Code CLI's own entry for that account's config folder
///   2. Our backup entry for that account (service "...ClaudeOAuthMirror",
///      suffixed with the slot for secondary accounts)
///
/// Limit Counter only ever *reads* entry 1, and only writes entry 2. That
/// asymmetry is load-bearing: a cross-app write to Claude Code's item resets
/// its keychain grant, and the CLI reads that item by shelling out to
/// `security find-generic-password` several times a minute — so every one of
/// those reads then puts up a "security wants to access key" password prompt
/// until the user runs /login and the CLI recreates the item.
///
/// Entry 1 is read the way Claude Code reads it, through `/usr/bin/security`,
/// whenever the item's access list proves that is prompt-free — which it is
/// for anything Claude Code wrote. Every other read is flagged so that macOS
/// fails it rather than asking, except the last-resort in-process read of an
/// explicit refresh, which is the one place a prompt is welcome. See
/// `ClaudeCodeKeychainReadPlanner`.
private nonisolated struct ClaudeKeychainStore {
    static let claudeCodeService = ClaudeConfigDirKeychain.baseService
    static let backupService = "com.chrisizatt.LLMUsageCounter.ClaudeOAuthMirror"

    /// Claude Code item names to try, best guess first.
    let cliServices: [String]
    let backupService: String
    /// The CLI's plaintext fallback (`<config dir>/.credentials.json`), which
    /// it writes only when its keychain write fails. Read as a last resort.
    let plaintextFallbackURL: URL?
    let bookmarkData: Data?

    /// The primary account with no custom folder: exactly the store every
    /// earlier build used.
    static let primary = ClaudeKeychainStore(
        cliServices: [claudeCodeService],
        backupService: backupService,
        plaintextFallbackURL: nil,
        bookmarkData: nil
    )

    static func forAccount(
        _ account: ProviderAccountKey,
        configDir: String?,
        bookmarkData: Data?
    ) -> ClaudeKeychainStore {
        let defaultDir = defaultConfigDir()
        let candidates = ClaudeConfigDirKeychain.serviceNameCandidates(
            forConfigDir: configDir,
            defaultConfigDir: defaultDir
        )
        let resolvedDir = (configDir?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        return ClaudeKeychainStore(
            cliServices: candidates,
            backupService: account.isPrimary ? backupService : "\(backupService).\(account.slot)",
            plaintextFallbackURL: resolvedDir.map { URL(fileURLWithPath: $0).appendingPathComponent(".credentials.json") },
            bookmarkData: bookmarkData
        )
    }

    static func defaultConfigDir() -> String {
        ClaudeConfigDirKeychain.realHomeDirectory() + "/.claude"
    }

    private static var account: String { NSUserName() }

    /// Our own item, read silently. It was written by this app, so a silent
    /// read works — unless a differently signed build (a development build
    /// beside the installed one) wrote it, in which case it reads as absent
    /// and `writeBackup` replaces it rather than letting macOS ask.
    func readBackup() -> ClaudeOAuthCredentials? {
        guard let data = Self.readData(service: backupService, interactive: false) else { return nil }
        return Self.credentials(fromKeychainPayloadData: data)
    }

    /// Whether Claude Code has rewritten its item since `writeBackup` last
    /// copied it — the only place our item is written.
    ///
    /// Only the two items' modification dates are read. Attributes carry no
    /// secret, so this needs no grant on the CLI's item, cannot prompt, and
    /// leaves the read budget for the credential itself.
    func claudeCodeRewroteSinceBackup() -> Bool {
        ClaudeConfigDirKeychain.claudeCodeRewroteItem(
            claudeCodeModifiedAt: cliServices.lazy.compactMap { Self.modificationDate(service: $0) }.first,
            copyModifiedAt: Self.modificationDate(service: backupService)
        )
    }

    private static func modificationDate(service: String) -> Date? {
        var query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrService as String:      service,
            kSecAttrAccount as String:      account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String:       kSecMatchLimitOne
        ]
        ClaudeCodeKeychainNoUIQuery.apply(to: &query)
        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any] else {
            return nil
        }
        return attributes[kSecAttrModificationDate as String] as? Date
    }

    /// Reads Claude Code's current credential payload.
    ///
    /// The mirror is nothing more than a cache of what the CLI last held; it
    /// spares us a cross-app read on every dashboard tick. Claude Code mints
    /// and renews the credential and stays its only writer, so once the cache
    /// nears expiry the only way forward is to read the CLI's item again.
    ///
    /// Each candidate item name is inspected before it is read, so a name
    /// that does not exist costs nothing the user can see, and a name that
    /// does is read by the first route that cannot prompt. A background cycle
    /// that finds the item but no silent route reports that instead of
    /// asking; an explicit refresh may ask, as the last resort.
    func readClaudeCode(using readBudget: ClaudeCodeKeychainReadBudget) async -> ClaudeCodeKeychainReadOutcome {
        guard readBudget.claimRead() else { return .unavailable }

        var foundButUnread: String?
        for service in cliServices {
            let access: ClaudeCodeKeychainItemAccess
            switch ClaudeCodeKeychainAccessInspector.inspect(service: service, account: Self.account) {
            case .notFound:
                continue
            case .failed(let status):
                let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
                ClaudeOAuthLog.info("Could not look up Claude Code's keychain item \(service): OSStatus \(status) (\(detail))")
                continue
            case .found(let inspected):
                access = inspected
            }

            let routes = ClaudeCodeKeychainReadPlanner.routes(
                for: access,
                allowsInteraction: readBudget.allowsInteraction
            )
            let plan = routes.isEmpty
                ? "no route that cannot prompt; leaving it until the next Refresh"
                : "trying " + routes.map { $0.logName }.joined(separator: ", then ")
            ClaudeOAuthLog.info("Claude Code's keychain item \(service): security tool \(access.securityTool), this app \(access.thisApp); \(plan)")
            for route in routes {
                if let data = await Self.read(service: service, route: route) {
                    return .payload(data, via: route, service: service)
                }
            }
            foundButUnread = service
        }

        if let data = readPlaintextFallbackData() {
            return .payload(data, via: .plaintextFile, service: plaintextFallbackURL?.path ?? "")
        }
        if let service = foundButUnread {
            return .needsUserApproval(service: service)
        }
        return .unavailable
    }

    private static func read(service: String, route: ClaudeCodeKeychainReadRoute) async -> Data? {
        switch route {
        case .securityTool:
            switch await ClaudeCodeSecurityToolReader.read(service: service, account: account) {
            case .payload(let data):
                return data
            case .itemNotFound:
                ClaudeOAuthLog.info("\(ClaudeCodeSecurityToolReader.executablePath) found no item named \(service) for this user")
                return nil
            case .failed(let reason):
                ClaudeOAuthLog.error("Reading \(service) through the security tool failed: \(reason)")
                return nil
            }
        case .inProcessSilent:
            return readData(service: service, interactive: false)
        case .inProcessInteractive:
            return readData(service: service, interactive: true)
        case .plaintextFile:
            return nil
        }
    }

    /// `<config dir>/.credentials.json`, the CLI's own plaintext fallback. Only
    /// reachable inside the folder grant the user gave this account.
    private func readPlaintextFallbackData() -> Data? {
        guard let fileURL = plaintextFallbackURL else { return nil }
        var scopedURL: URL?
        if let bookmarkData {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            scopedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        }
        let didStart = scopedURL?.startAccessingSecurityScopedResource() ?? false
        defer { if didStart { scopedURL?.stopAccessingSecurityScopedResource() } }
        let resolvedURL = scopedURL.map { $0.appendingPathComponent(".credentials.json") } ?? fileURL
        guard let data = try? Data(contentsOf: resolvedURL),
              data.count <= 64 * 1024,
              (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil else {
            return nil
        }
        return data
    }

    static func credentials(fromKeychainPayloadData data: Data) -> ClaudeOAuthCredentials? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return credentials(fromKeychainPayload: json)
    }

    private static func credentials(fromKeychainPayload json: [String: Any]) -> ClaudeOAuthCredentials? {
        guard let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty else {
            return nil
        }
        return ClaudeOAuthCredentials(
            accessToken: token,
            refreshToken: oauth["refreshToken"] as? String,
            expiresAtMillis: (oauth["expiresAt"] as? NSNumber)?.doubleValue,
            scopes: (oauth["scopes"] as? [String]) ?? [],
            rawOAuthDict: oauth
        )
    }

    /// One `SecItemCopyMatching` for the item's data. A non-interactive read
    /// fails with `errSecInteractionNotAllowed` where macOS would have asked.
    private static func readData(service: String, interactive: Bool) -> Data? {
        var query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne
        ]
        if !interactive {
            ClaudeCodeKeychainNoUIQuery.apply(to: &query)
        }
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
                ClaudeOAuthLog.info("\(interactive ? "Interactive" : "Silent") read of \(service) failed: OSStatus \(status) (\(detail))")
            }
            return nil
        }
        return item as? Data
    }

    /// Writes the credential to **our own** mirror item, dropping the refresh
    /// token on the way in. Returns true on success.
    ///
    /// Two deliberate restrictions are baked into the signature:
    ///
    /// * The service is not a parameter. Limit Counter must never write
    ///   Claude Code's item: a cross-app write resets that item's keychain
    ///   grant, and the CLI — which shells out to `security
    ///   find-generic-password` several times a minute — then has to ask for
    ///   the login keychain password on every one of those reads.
    /// * The refresh token is stripped. Claude Code owns renewal, so a second
    ///   copy of the long-lived secret buys nothing and would give a future
    ///   code path something to renew with, which is how the two copies of
    ///   the lineage started fighting in the first place.
    ///
    /// The write never prompts either: if macOS would ask before letting this
    /// build update an item another build of the app wrote, the item is
    /// replaced instead.
    @discardableResult
    func writeBackup(_ creds: ClaudeOAuthCredentials) -> Bool {
        let payload: [String: Any] = ["claudeAiOauth": creds.mirrorPayload]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            print("[ClaudeKeychainStore] Failed to serialize the credential mirror")
            return false
        }

        let itemQuery: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: backupService,
            kSecAttrAccount as String: Self.account
        ]
        var silentQuery = itemQuery
        ClaudeCodeKeychainNoUIQuery.apply(to: &silentQuery)

        // Try update first; if the item doesn't exist, add it.
        let updateStatus = SecItemUpdate(silentQuery as CFDictionary, [kSecValueData: data] as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecInteractionNotAllowed || updateStatus == errSecAuthFailed {
            // Another build of this app owns the item. Replace it; deleting
            // needs no decrypt grant and therefore never asks.
            print("[ClaudeKeychainStore] The mirror belongs to a differently signed build; replacing it")
            let deleteStatus = SecItemDelete(silentQuery as CFDictionary)
            if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
                let detail = SecCopyErrorMessageString(deleteStatus, nil) as String? ?? "Unknown Keychain error"
                print("[ClaudeKeychainStore] SecItemDelete for the mirror failed: OSStatus \(deleteStatus) (\(detail))")
                return false
            }
            return Self.addBackup(attributes: itemQuery, data: data)
        }
        if updateStatus == errSecItemNotFound {
            return Self.addBackup(attributes: itemQuery, data: data)
        }
        let detail = SecCopyErrorMessageString(updateStatus, nil) as String? ?? "Unknown Keychain error"
        print("[ClaudeKeychainStore] SecItemUpdate for the mirror failed: OSStatus \(updateStatus) (\(detail))")
        return false
    }

    private static func addBackup(attributes: [String: Any], data: Data) -> Bool {
        var addQuery = attributes
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            let detail = SecCopyErrorMessageString(addStatus, nil) as String? ?? "Unknown Keychain error"
            print("[ClaudeKeychainStore] SecItemAdd for the mirror failed: OSStatus \(addStatus) (\(detail))")
            return false
        }
        return true
    }
}

/// The refresh grant Claude Code uses, kept here but **deliberately not wired
/// up**.
///
/// Limit Counter used to renew the credential itself so the meters survived
/// stretches where the CLI never ran. That shared one refresh-token lineage
/// between two processes, and handing the result back to Claude Code meant
/// writing the CLI's keychain item — which reset its keychain grant and left
/// the CLI asking for the login password on every read. Renewal now belongs
/// to the CLI alone; `ClaudeOAuthTokenManager` only reads.
///
/// What remains is the endpoint, client id and scope set, which were
/// expensive to establish and are covered by tests. Nothing in the app calls
/// `refresh(_:)`, and nothing should without solving the lineage problem
/// first.
nonisolated enum ClaudeOAuthRefreshClient {
    /// Claude Code's public OAuth client id. Reusing it would keep anything we
    /// mint interchangeable with the CLI's own credential.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenEndpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!

    /// The scope set Claude Code signs in with. `user:profile` is the one
    /// `/api/oauth/usage` requires — a token minted without it (as
    /// `claude setup-token` does, which is inference-only) cannot read the
    /// quota meters at all.
    static let scopes = [
        "user:profile",
        "user:inference",
        "user:sessions:claude_code",
        "user:mcp_servers",
        "user:file_upload"
    ]

    enum RefreshError: Error, CustomStringConvertible {
        case noRefreshToken
        case rejected(status: Int)
        case malformedResponse
        case transport(Error)

        var description: String {
            switch self {
            case .noRefreshToken:      return "no refresh token stored"
            case .rejected(let status): return "token endpoint returned HTTP \(status)"
            case .malformedResponse:   return "token endpoint returned an unparseable body"
            case .transport(let error): return "network error: \(error.localizedDescription)"
            }
        }

        /// A rejected refresh token is terminal — retrying cannot fix it, and
        /// the user has to sign in again in Claude Code.
        var isTerminal: Bool {
            switch self {
            case .noRefreshToken: return true
            case .rejected(let status): return status == 400 || status == 401 || status == 403
            case .malformedResponse, .transport: return false
            }
        }

        /// How long to wait before trying again. The token endpoint rate-limits
        /// without sending `Retry-After`, so a 429 gets its own longer pause
        /// rather than the generic transient one.
        var retryDelay: TimeInterval {
            switch self {
            case .rejected(let status) where status == 429: return 15 * 60
            default: return 5 * 60
            }
        }
    }

    static func refresh(_ credentials: ClaudeOAuthCredentials) async throws -> ClaudeOAuthCredentials {
        let request = try refreshRequest(for: credentials)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw RefreshError.transport(error)
        }

        return try Self.credentials(
            fromRefreshResponse: data,
            status: (response as? HTTPURLResponse)?.statusCode ?? 0,
            base: credentials
        )
    }

    static func refreshRequest(for credentials: ClaudeOAuthCredentials) throws -> URLRequest {
        guard let refreshToken = credentials.refreshToken, !refreshToken.isEmpty else {
            throw RefreshError.noRefreshToken
        }

        var request = URLRequest(url: tokenEndpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
            "scope": scopes.joined(separator: " ")
        ])
        return request
    }

    static func credentials(
        fromRefreshResponse data: Data,
        status: Int,
        base: ClaudeOAuthCredentials,
        now: Date = Date()
    ) throws -> ClaudeOAuthCredentials {
        guard status == 200 else {
            throw RefreshError.rejected(status: status)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty,
              let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue else {
            throw RefreshError.malformedResponse
        }

        // The endpoint omits `refresh_token` when it does not rotate; keeping
        // the existing one then leaves both stores valid.
        let rotated = json["refresh_token"] as? String
        let grantedScopes = (json["scope"] as? String)?
            .split(separator: " ")
            .map(String.init)

        return base.applyingRefreshedTokens(
            accessToken: accessToken,
            refreshToken: rotated ?? base.refreshToken,
            expiresAt: now.addingTimeInterval(expiresIn),
            scopes: grantedScopes
        )
    }
}

/// Resolves Anthropic OAuth access tokens.
///
/// Claude Code owns this credential outright: it mints the eight-hour tokens
/// and it is the only thing that renews them. Limit Counter reads the CLI's
/// keychain item, caches what it finds, and does nothing else. It never writes
/// that item and never runs the refresh grant on the CLI's lineage.
///
/// Both of those used to happen and both broke the CLI. A cross-app write
/// resets the item's keychain grant, after which Claude Code's own
/// `security find-generic-password` — which it runs several times a minute —
/// asks for the login keychain password on every single read. Renewing the
/// shared lineage was the other half of the trap: a rotated refresh token
/// leaves the CLI holding a dead one.
///
/// The price is that the meters go quiet once Claude Code has been idle for
/// longer than a token lifetime. Running the CLI brings them straight back.
private enum ClaudeOAuthTokenResolution {
    case token(String)
    case unavailable
    case requiresUserInitiatedRecovery
    /// Claude Code's item is there and current, but macOS will not hand it
    /// to Limit Counter without the user approving the access again.
    case requiresKeychainReapproval
}

/// What a read of Claude Code's item means for the token manager, once the
/// payload has been parsed inside the actor.
private nonisolated enum ClaudeCodeKeychainReadResult {
    case credentials(ClaudeOAuthCredentials)
    case needsUserApproval
    case unavailable
}

private actor ClaudeOAuthTokenManager {
    static let shared = ClaudeOAuthTokenManager()

    private static let instancesLock = NSLock()
    nonisolated(unsafe) private static var instances: [ProviderAccountKey: ClaudeOAuthTokenManager] = [:]

    /// One manager per account: the read throttle is per keychain item, and
    /// two accounts reading in the same minute are two items.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeOAuthTokenManager {
        guard !account.isPrimary else { return shared }
        instancesLock.lock()
        defer { instancesLock.unlock() }
        if let existing = instances[account] { return existing }
        let manager = ClaudeOAuthTokenManager()
        instances[account] = manager
        return manager
    }

    /// Read Claude Code's item again once our cached copy is this close to
    /// expiry. The CLI renews a few minutes before its own token lapses, so
    /// looking again inside the last ten minutes usually finds the fresh one.
    private let cacheBuffer: TimeInterval = 10 * 60

    /// A credential inside this window is too close to the edge to hand to a
    /// network call at all.
    private let unusableBuffer: TimeInterval = 60

    /// Background reads are throttled: the dashboard refreshes every 15-60s
    /// and there is nothing to gain from asking securityd that often.
    private var lastSilentAttemptAt: Date?

    private func permittedBudget(_ budget: ClaudeCodeKeychainReadBudget?) -> ClaudeCodeKeychainReadBudget? {
        guard let budget else { return nil }
        if !budget.allowsInteraction {
            let now = Date()
            if let lastSilentAttemptAt, now.timeIntervalSince(lastSilentAttemptAt) < 120 { return nil }
            lastSilentAttemptAt = now
        }
        return budget
    }

    /// Reads Claude Code's item, parses it and refreshes our cache of it.
    private func readFromClaudeCode(
        using budget: ClaudeCodeKeychainReadBudget,
        store: ClaudeKeychainStore
    ) async -> ClaudeCodeKeychainReadResult {
        switch await store.readClaudeCode(using: budget) {
        case .payload(let data, let route, let service):
            guard let credentials = ClaudeKeychainStore.credentials(fromKeychainPayloadData: data) else {
                // Claude Code 2.1.x keeps MCP server sign-ins in the same item;
                // one that holds only those means the CLI itself is signed out.
                ClaudeOAuthLog.info("\(service) (read via \(route.logName)) holds no claude.ai sign-in; start Claude Code and use /login")
                return .unavailable
            }
            if !store.writeBackup(credentials) {
                ClaudeOAuthLog.error("Read Claude Code's credential but could not cache it; the next cycle will read the CLI's item again")
            }
            return .credentials(credentials)
        case .needsUserApproval(let service):
            ClaudeOAuthLog.info("macOS would ask before letting Limit Counter read \(service), and a background refresh never asks; click Refresh and choose Always Allow")
            return .needsUserApproval
        case .unavailable:
            return .unavailable
        }
    }

    /// Returns a usable access token, re-reading Claude Code's item whenever
    /// our cached copy is within `cacheBuffer` of expiry or the CLI has
    /// rewritten its item since we copied it.
    func currentAccessTokenFromKeychain(
        readBudget: ClaudeCodeKeychainReadBudget?,
        store: ClaudeKeychainStore
    ) async -> ClaudeOAuthTokenResolution {
        let cached = store.readBackup()

        // Steady state: the cache still has real time left, so this costs
        // neither cross-app access nor a round trip — unless Claude Code has
        // rewritten its item since we copied it. A `/login` to another
        // account does exactly that, and our copy would otherwise keep
        // reporting the old account until it nears expiry, hours later.
        if let cached, !cached.needsRefresh(buffer: cacheBuffer),
           readBudget == nil || !store.claudeCodeRewroteSinceBackup() {
            return .token(cached.accessToken)
        }

        let recoveryEnabled = readBudget != nil

        if let budget = permittedBudget(readBudget) {
            switch await readFromClaudeCode(using: budget, store: store) {
            case .credentials(let fromCLI):
                if !fromCLI.needsRefresh(buffer: unusableBuffer) {
                    return .token(fromCLI.accessToken)
                }
                // Claude Code's own token has lapsed, so the CLI has not run in
                // over eight hours. Only running it can mint another one.
                ClaudeOAuthLog.info("Claude Code's stored token has expired; only the CLI can renew it — run Claude Code to bring the meters back")
                return .requiresUserInitiatedRecovery
            case .needsUserApproval:
                // The CLI's item is current; ours may still be. Keep sending
                // the cached token while it has life left, and otherwise say
                // what unblocks the read.
                if let cached, !cached.needsRefresh(buffer: unusableBuffer) {
                    return .token(cached.accessToken)
                }
                return .requiresKeychainReapproval
            case .unavailable:
                break
            }
        }

        // No fresh read was available — no grant, or the throttle held us
        // back. A cached token that has not actually expired is still worth
        // sending; the API call will say for certain whether it is dead.
        if let cached, !cached.needsRefresh(buffer: unusableBuffer) {
            return .token(cached.accessToken)
        }

        return recoveryEnabled ? .requiresUserInitiatedRecovery : .unavailable
    }

    /// Recovery path for when the token we sent was rejected mid-flight:
    /// Claude Code may have renewed underneath us since we last cached.
    func accessTokenAfterOAuthFailure(
        rejectedToken: String?,
        reason: String,
        readBudget: ClaudeCodeKeychainReadBudget?,
        store: ClaudeKeychainStore
    ) async -> String? {
        guard let budget = permittedBudget(readBudget),
              case .credentials(let fromCLI) = await readFromClaudeCode(using: budget, store: store),
              fromCLI.accessToken != rejectedToken else {
            return nil
        }
        ClaudeOAuthLog.info("\(reason) — retrying with Claude Code's current keychain token")
        return fromCLI.accessToken
    }

    /// Clears the silent-read throttle so an explicit user action gets a real
    /// attempt rather than being skipped.
    func resetReadThrottle() {
        lastSilentAttemptAt = nil
    }
}

/// Reads local Claude Code transcript metadata and usage snapshots.
/// If an OAuth token is supplied, fetches live 5-hour/7-day quota meters instead.
/// Everything about one Claude account that differs from another: which
/// keychain items hold its token, which caches hold its readings, and which
/// config folder its transcripts live in.
private nonisolated struct ClaudeAccountContext {
    let account: ProviderAccountKey
    let configDir: String?
    let keychainStore: ClaudeKeychainStore
    let cache: ClaudeOAuthResponseCache
    let tokenManager: ClaudeOAuthTokenManager
    let scanCoordinator: ClaudeLocalEventScanCoordinator

    init(account: ProviderAccountKey, credentials: ProviderCredential?) {
        self.account = account
        let configDir = credentials?.normalizedCustomEndpoint
        self.configDir = configDir
        let bookmarkData = credentials?.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
            ?? credentials?.bookmarkData
        if account.isPrimary, configDir == nil {
            keychainStore = .primary
        } else {
            keychainStore = .forAccount(account, configDir: configDir, bookmarkData: bookmarkData)
        }
        cache = .forAccount(account)
        tokenManager = .forAccount(account)
        scanCoordinator = .forAccount(account)
    }

    /// Runs Claude Code as this account.
    var cliCommand: String {
        ClaudeConfigDirKeychain.cliCommand(forConfigDir: configDir, defaultConfigDir: ClaudeKeychainStore.defaultConfigDir())
    }

    /// Renews this account's sign-in without spending quota.
    var renewCommand: String {
        ClaudeConfigDirKeychain.renewCommand(forConfigDir: configDir, defaultConfigDir: ClaudeKeychainStore.defaultConfigDir())
    }
}

public struct ClaudeProviderClient: UserInitiatedProviderClient, AccountScopedProviderClient {
    public let providerID: ProviderID = .claude

    private let fileManager: FileManager
    private let apiUsageLane: APIUsageReportLane
    private let subscriptionWaitSeconds: TimeInterval
    private let subscriptionFetcher: ((ProviderCredential?, ProviderAccountKey, Bool) async throws -> QuotaSnapshot)?

    public init(fileManager: FileManager = .default) {
        self.init(fileManager: fileManager, apiUsageLane: .shared)
    }

    init(
        fileManager: FileManager = .default,
        apiUsageLane: APIUsageReportLane,
        subscriptionWaitSeconds: TimeInterval = 12,
        subscriptionFetcher: ((ProviderCredential?, ProviderAccountKey, Bool) async throws -> QuotaSnapshot)? = nil
    ) {
        self.fileManager = fileManager
        self.apiUsageLane = apiUsageLane
        self.subscriptionWaitSeconds = subscriptionWaitSeconds
        self.subscriptionFetcher = subscriptionFetcher
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.claude), userInitiated: userInitiated)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        // Console reporting must run even when Claude Code is signed out or
        // its subscription read fails. Both sources start independently.
        async let apiReport = apiUsageLane.report(for: .anthropic, credentials: credentials, userInitiated: userInitiated)
        do {
            let snapshot: QuotaSnapshot
            if APIUsageCredentialField.adminKey(for: .anthropic, in: credentials) != nil {
                snapshot = try await subscriptionSnapshotWithinBudget(credentials: credentials, account: account, userInitiated: userInitiated).get()
            } else {
                snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
            }
            return await snapshot.withAPIUsage(apiReport)
        } catch {
            guard let report = await apiReport else { throw error }
            let cached = ClaudeOAuthResponseCache.forAccount(account).staleFallback()
            return QuotaSnapshot(
                providerID: .claude, displayName: "Claude Code", planName: cached?.planName ?? "Console API",
                windows: cached?.windows ?? [], stats: cached?.stats ?? [], balances: cached?.balances ?? [],
                signals: [QuotaSignal(kind: .unexpectedRecovery, title: "Claude Code usage unavailable",
                                      message: error.localizedDescription, severity: .warning,
                                      announcementEligible: false)],
                events: cached?.events ?? [],
                fetchState: report.amount != nil ? .success : .error,
                fetchedAt: cached?.fetchedAt ?? report.fetchedAt,
                accountSlot: account.slot,
                accountFingerprint: cached?.accountFingerprint
            ).withAPIUsage(report)
        }
    }

    private func subscriptionSnapshotWithinBudget(
        credentials: ProviderCredential?, account: ProviderAccountKey, userInitiated: Bool
    ) async -> Result<QuotaSnapshot, Error> {
        await withCheckedContinuation { continuation in
            let state = ClaudeTimeoutRaceState<Result<QuotaSnapshot, Error>>(continuation)
            let fetchTask = Task {
                do {
                    let snapshot: QuotaSnapshot
                    if let subscriptionFetcher {
                        snapshot = try await subscriptionFetcher(credentials, account, userInitiated)
                    } else {
                        snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
                    }
                    _ = state.resume(with: .success(snapshot))
                } catch {
                    _ = state.resume(with: .failure(error))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, subscriptionWaitSeconds) * 1_000_000_000))
                if state.resume(with: .failure(ProviderFetchError.networkError(underlying: URLError(.timedOut)))) {
                    fetchTask.cancel()
                }
            }
        }
    }

    private func fetchAccountSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let context = ClaudeAccountContext(account: account, credentials: credentials)
        // Resolution order:
        //   1. Token typed/pasted in Settings (always honored as-is)
        //   2. Our cached copy of Claude Code's OAuth token, while it is fresh
        //      and the CLI has not rewritten its item since we copied it
        //   3. A re-read of Claude Code's keychain item (silent in background)
        //   4. ~/.claude/.oauth_token file (headless / CI installs)
        let storedToken = credentials?.normalizedAccessToken
        let manualToken = storedToken?.hasPrefix("sk-ant-admin") == true ? nil : storedToken
        let claudeCodeKeychainFallbackEnabled = ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(in: credentials)
        let claudeCodeReadBudget = ClaudeOAuthCredentialPolicy.makeClaudeCodeKeychainReadBudget(
            enabled: claudeCodeKeychainFallbackEnabled,
            userInitiated: userInitiated
        )
        var oauthToken = manualToken
        var tokenAllowsKeychainRecovery = false
        var tokenAllowsKeychainPlanLookup = false
        var requiresUserInitiatedKeychainRecovery = false
        var requiresKeychainReapproval = false

        if oauthToken == nil {
            // An explicit refresh is the user asking us to try properly, so
            // it lifts the throttle that spaces out background reads.
            if userInitiated {
                await context.tokenManager.resetReadThrottle()
            }
            let resolution = await context.tokenManager.currentAccessTokenFromKeychain(
                readBudget: claudeCodeReadBudget,
                store: context.keychainStore
            )
            switch resolution {
            case .token(let token):
                oauthToken = token
            case .requiresUserInitiatedRecovery:
                requiresUserInitiatedKeychainRecovery = true
            case .requiresKeychainReapproval:
                requiresKeychainReapproval = true
            case .unavailable:
                break
            }
            // Recovering from a rejected token means reading Claude Code's
            // item again, so it needs the same opt-in the first read did.
            tokenAllowsKeychainRecovery = oauthToken != nil && claudeCodeReadBudget != nil
            tokenAllowsKeychainPlanLookup = oauthToken != nil
        }
        if oauthToken == nil {
            oauthToken = Self.autoDetectedOAuthTokenFile(configDir: context.configDir)
        }
        if oauthToken == nil, requiresUserInitiatedKeychainRecovery {
            let renew = context.renewCommand
            let message = userInitiated
                ? "No usable Claude Code sign-in for this account. Run `\(renew)`, then refresh again. If it says you are signed out, start `\(context.cliCommand)` and use /login."
                : "Claude Code's sign-in for this account has expired, and only its CLI can renew it. Run `\(renew)` (it uses no quota), then refresh."
            throw ProviderFetchError.credentialExpired(message)
        }
        if oauthToken == nil, requiresKeychainReapproval {
            // Background refreshes never put up the macOS dialog, so when a
            // renewal has dropped this app from the item's grant the user has
            // to ask for it once more, from a refresh that is allowed to ask.
            throw ProviderFetchError.credentialExpired(
                "Claude Code renewed its sign-in, and macOS wants you to approve Limit Counter's access to the new Keychain item. Click Refresh and choose Always Allow."
            )
        }
        if let token = oauthToken, !token.isEmpty {
            // 1) Serve fresh cached snapshot if we hit the endpoint very recently.
            if let cached = context.cache.fresh() {
                print("[ClaudeProvider] Serving cached OAuth snapshot (fresh)")
                // Do not re-store cache hits here. The dashboard can refresh
                // every 15-60s; renewing the cache on read would keep old
                // OAuth meter values alive indefinitely.
                return cached
            }
            if context.cache.isBackingOff() {
                throw ProviderFetchError.rateLimited
            }
            print("[ClaudeProvider] OAuth token found — fetching live quota")
            do {
                return try await fetchOAuthSnapshotAndMerge(
                    context: context,
                    token: token,
                    credentials: credentials,
                    allowKeychainPlanLookup: tokenAllowsKeychainPlanLookup
                )
            } catch let error as ProviderFetchError {
                var effectiveError = error
                if tokenAllowsKeychainRecovery,
                   error.shouldRecoverClaudeOAuthFromKeychain,
                   let recoveredToken = await context.tokenManager.accessTokenAfterOAuthFailure(
                    rejectedToken: token,
                    reason: "OAuth usage fetch failed (\(error.localizedDescription))",
                    readBudget: claudeCodeReadBudget,
                       store: context.keychainStore
                   ) {
                    do {
                        return try await fetchOAuthSnapshotAndMerge(
                            context: context,
                            token: recoveredToken,
                            credentials: credentials,
                            allowKeychainPlanLookup: true
                        )
                    } catch let retryError as ProviderFetchError {
                        print("[ClaudeProvider] Claude Code keychain recovery retry failed (\(retryError.localizedDescription))")
                        effectiveError = retryError
                    }
                }

                if case .invalidCredential = effectiveError {
                    throw ProviderFetchError.credentialExpired(
                        "Claude Code's session for this account expired, and only its CLI renews it. Run `\(context.renewCommand)` (it uses no quota), then refresh manually (the first refresh may ask you to authorize Keychain access)."
                    )
                }
                if let stale = context.cache.staleFallback() {
                    print("[ClaudeProvider] OAuth fetch failure (\(effectiveError)) — serving last successful OAuth snapshot to preserve meters")
                    let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
                    let agbenchEvents = claudeTaskWraithEvents(account: context.account)
                    return mergeEvents(
                into: stale,
                events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
            )
                }

                if let localSnapshot = await loadLocalSnapshotIfAvailable(
                    context: context,
                    credentials: credentials,
                    context: "OAuth fetch failure (\(effectiveError.localizedDescription))"
                ) {
                    print("[ClaudeProvider] OAuth fetch failed and no cached OAuth snapshot available; falling back to local Claude transcript snapshot")
                    return localSnapshot
                }

                throw effectiveError
            }
        }

        if let stale = context.cache.staleFallback() {
            print("[ClaudeProvider] OAuth token unavailable — serving last successful OAuth snapshot to preserve meters")
            let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
            let agbenchEvents = claudeTaskWraithEvents(account: context.account)
            return mergeEvents(
                into: stale,
                events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
            )
        }

        // Fall back to local JSONL transcript parsing.
        let localSnapshot = try await loadLocalSnapshot(context: context, credentials: credentials, qos: .userInitiated)
        // Inject AGBench events here too so the local fallback path is
        // symmetric with the OAuth path above.
        let agbenchEvents = claudeTaskWraithEvents(account: context.account)
        guard !agbenchEvents.isEmpty else { return localSnapshot }
        return mergeEvents(
            into: localSnapshot,
            events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: localSnapshot.events)
        )
    }

    private func fetchOAuthSnapshotAndMerge(
        context: ClaudeAccountContext,
        token: String,
        credentials: ProviderCredential?,
        allowKeychainPlanLookup: Bool
    ) async throws -> QuotaSnapshot {
        let oauthSnapshot = try await fetchOAuthQuota(
            context: context,
            token: token,
            allowKeychainPlanLookup: allowKeychainPlanLookup
        )
        // Seed the source-aware fallback immediately. Local transcript scans
        // can be slow on large histories and must never make a successful
        // quota response disappear if the coordinator timeout wins the race.
        let immediatelyCached = mergeEvents(
            into: oauthSnapshot,
            events: previousClaudeEvents(account: context.account)
        )
        context.cache.store(immediatelyCached)

        // Augment OAuth quota meters with locally-captured 2-hour buckets so
        // the activity heatmap still shows Claude usage even when the OAuth
        // path has no per-event data.
        let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
        // Plus AGBench's unified usage.json for any Claude runs driven
        // through TaskWraith. No-op without the bookmark.
        let agbenchEvents = claudeTaskWraithEvents(account: context.account)
        let merged = mergeEvents(
            into: oauthSnapshot,
            events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
        )
        context.cache.store(merged)
        return merged
    }

    private func loadLocalSnapshot(
        context: ClaudeAccountContext,
        credentials: ProviderCredential?,
        qos: DispatchQoS.QoSClass
    ) async throws -> QuotaSnapshot {
        let rootURL = resolvedClaudeRootURL(credentials: credentials)
        let bookmarkData = claudeBookmarkData(from: credentials)
        let reader = ClaudeCodeLocalStateReader(fileManager: fileManager)

        print("[ClaudeProvider] Reading local Claude Code logs from: \(rootURL.path)")
        let rawSnapshot: QuotaSnapshot = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                var accessURL = rootURL
                var didStartAccessing = false

                if let bookmarkData,
                   let bookmarkedURL = Self.resolvedSecurityScopedURL(from: bookmarkData) {
                    accessURL = bookmarkedURL
                    didStartAccessing = accessURL.startAccessingSecurityScopedResource()
                    print("[ClaudeProvider] Using security-scoped bookmark: \(accessURL.path)")
                }

                defer {
                    if didStartAccessing {
                        accessURL.stopAccessingSecurityScopedResource()
                    }
                }

                do {
                    continuation.resume(returning: try reader.loadSnapshot(rootURL: accessURL))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let events = ClaudeHeatmapEventHistory.merged(
            current: rawSnapshot.events,
            previous: previousClaudeEvents(account: context.account)
        )
        return rawSnapshot.withEvents(events)
    }

    private func loadLocalSnapshotIfAvailable(
        context: ClaudeAccountContext,
        credentials: ProviderCredential?,
        context reason: String
    ) async -> QuotaSnapshot? {
        do {
            let snapshot = try await loadLocalSnapshot(context: context, credentials: credentials, qos: .utility)
            logLocalSnapshotOutcome(snapshot, context: reason)
            return snapshot
        } catch {
            print("[ClaudeProvider] Local scan FAILED during \(reason) (\(error.localizedDescription))")
            return nil
        }
    }

    /// Best-effort local JSONL event extraction. Returns 2-hour bucketed
    /// `UsageEvent`s seen in `~/.claude/projects/**` so the activity heatmap
    /// still shows Claude even when the OAuth path supplies the quota meters.
    /// Returns `[]` for any error (no bookmark, no transcripts, sandbox denial).
    private func loadLocalEvents(context: ClaudeAccountContext, credentials: ProviderCredential?) async -> [UsageEvent] {
        guard let snapshot = await loadLocalSnapshotIfAvailable(context: context, credentials: credentials, context: "OAuth enrichment") else {
            return []
        }
        return snapshot.events
    }

    /// TaskWraith's usage file does not say which account ran, so its runs belong to the
    /// primary account alone rather than repeating on every account's card.
    private func claudeTaskWraithEvents(account: ProviderAccountKey) -> [UsageEvent] {
        account.isPrimary ? AGBenchUsageReader.loadEvents(forProviderKey: "claude") : []
    }

    private func eventsForOAuthEnrichment(context: ClaudeAccountContext, credentials: ProviderCredential?) async -> [UsageEvent] {
        // Keep local enrichment comfortably inside SyncCoordinator's 15s
        // provider timeout. Long scans continue in the background and persist
        // their buckets for the next refresh, so quota availability never
        // depends on transcript size.
        if let localEvents = await loadLocalEventsWithinTimeout(
            context: context,
            credentials: credentials,
            timeoutSeconds: 4
        ), !localEvents.isEmpty {
            return localEvents
        }

        let previousEvents = previousClaudeEvents(account: context.account)
        if !previousEvents.isEmpty {
            print("[ClaudeProvider] Reusing \(previousEvents.count) previous Claude heatmap buckets for live OAuth snapshot")
        }
        return previousEvents
    }

    private func loadLocalEventsWithinTimeout(
        context: ClaudeAccountContext,
        credentials: ProviderCredential?,
        timeoutSeconds: TimeInterval
    ) async -> [UsageEvent]? {
        if let cached = await context.scanCoordinator.cachedEvents(maxAge: 5 * 60) {
            print("[ClaudeProvider] Reusing \(cached.count) locally-scanned Claude heatmap buckets")
            return cached
        }

        guard let loadTask = await context.scanCoordinator.startIfIdle({
            await loadLocalEvents(context: context, credentials: credentials)
        }) else {
            print("[ClaudeProvider] Local heatmap enrichment scan already in progress; reusing previous Claude heatmap buckets")
            return nil
        }

        return await withCheckedContinuation { continuation in
            let state = ClaudeTimeoutRaceState<[UsageEvent]?>(continuation)
            Task {
                let events = await loadTask.value
                // If the timeout won the race we still finish the scan
                // and persist its results so the NEXT fetch sees fresh
                // buckets rather than reusing the same stale cache
                // forever. The current fetch already returned with the
                // cached fallback, but the heatmap will catch up on the
                // next refresh.
                if !state.resume(with: events) {
                    if !events.isEmpty {
                        persistLateClaudeScan(context: context, events: events)
                    }
                }
            }

            Task {
                let nanoseconds = UInt64(max(0, timeoutSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                if state.resume(with: nil) {
                    print("[ClaudeProvider] Local heatmap enrichment timed out after \(timeoutSeconds.compactString)s; scan will finish in background and persist for the next fetch")
                    // Do NOT cancel the load task — let it finish so its
                    // events get persisted for the next refresh.
                }
            }
        }
    }

    /// Updates the persisted Claude snapshot with freshly-scanned events
    /// when a scan finishes after the OAuth fetch already returned with
    /// cached fallback buckets. The card meters were already correct
    /// (they come from the live OAuth response); only the heatmap events
    /// need to be refreshed.
    private func persistLateClaudeScan(context: ClaudeAccountContext, events: [UsageEvent]) {
        let store = QuotaSnapshotStore.shared
        guard let existing = store.snapshot(for: context.account) else {
            return
        }
        store.upsert(existing.withEvents(events))
        print("[ClaudeProvider] Persisted \(events.count) late-arriving Claude heatmap buckets for next refresh")
    }

    private func logLocalSnapshotOutcome(_ snapshot: QuotaSnapshot, context: String) {
        if snapshot.events.isEmpty {
            print("[ClaudeProvider] Local scan during \(context) produced 0 heatmap buckets")
        } else {
            let oldest = snapshot.events.map(\.timestamp).min().map { String(describing: $0) } ?? "<unknown>"
            let newest = snapshot.events.map(\.timestamp).max().map { String(describing: $0) } ?? "<unknown>"
            print("[ClaudeProvider] Local scan during \(context) produced \(snapshot.events.count) heatmap buckets (oldest=\(oldest) newest=\(newest))")
        }
    }

    private func previousClaudeEvents(account: ProviderAccountKey, lookbackDays: Int = ClaudeHeatmapEventBucketer.defaultRetentionDays) -> [UsageEvent] {
        let horizon = Date().addingTimeInterval(-Double(lookbackDays) * 24 * 60 * 60)
        return QuotaSnapshotStore.shared.loadSnapshots()
            .first { $0.accountKey == account && $0.fetchState == .success }?
            .events
            // Buckets only. Older builds appended raw per-run `.message` events
            // here on every refresh, so a persisted list can still hold tens of
            // thousands of duplicates; re-reading them would carry that
            // inflation forward for ever. Buckets are keyed by wall-clock start,
            // so they survive the round trip without accumulating.
            .filter { $0.type == .bucket && $0.timestamp >= horizon } ?? []
    }

    /// Returns a copy of `snapshot` with `events` attached. All other fields
    /// preserved verbatim. Used to graft local-disk activity events onto the
    /// server-provided OAuth quota snapshot.
    private func mergeEvents(into snapshot: QuotaSnapshot, events: [UsageEvent]) -> QuotaSnapshot {
        guard !events.isEmpty else { return snapshot }
        // `withEvents` carries the account fields; a field-by-field copy here
        // would silently file a secondary account's reading under the primary.
        return snapshot.withEvents(events)
    }

    // Claude rebuilds bounded heatmap buckets from local transcripts on each
    // successful scan, so it does not use the raw-event history merge above.

    private func resolvedClaudeRootURL(credentials: ProviderCredential?) -> URL {
        if let customPath = credentials?.normalizedCustomEndpoint, !customPath.isEmpty {
            return URL(fileURLWithPath: customPath)
        }

        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        return URL(fileURLWithPath: realHomePath).appendingPathComponent(".claude")
    }

    private func claudeBookmarkData(from credentials: ProviderCredential?) -> Data? {
        guard let encoded = credentials?.extraFields?["bookmarkData"],
              let data = Data(base64Encoded: encoded) else {
            return nil
        }

        return data
    }

    private static func resolvedSecurityScopedURL(from bookmarkData: Data) -> URL? {
        var isStale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        return try? URL(
            resolvingBookmarkData: bookmarkData,
            options: options,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    /// Plain-text token file fallback used in headless / CI setups where
    /// `claude auth login --claudeai` is impractical. Keychain-based lookup
    /// and read-only Claude Code recovery are handled by
    /// `ClaudeOAuthTokenManager`.
    private static func autoDetectedOAuthTokenFile(configDir accountConfigDir: String?) -> String? {
        let homePath = NSHomeDirectory()
        let realHome: String
        if let r = homePath.range(of: "/Library/Containers/") {
            realHome = String(homePath[..<r.lowerBound])
        } else {
            realHome = homePath
        }
        let configDir = accountConfigDir
            ?? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? (realHome + "/.claude")
        guard let raw = try? String(contentsOfFile: configDir + "/.oauth_token", encoding: .utf8) else {
            return nil
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    // MARK: - OAuth Live Quota

    private func fetchOAuthQuota(
        context: ClaudeAccountContext,
        token: String,
        allowKeychainPlanLookup: Bool
    ) async throws -> QuotaSnapshot {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else {
            throw ProviderFetchError.networkError(underlying: URLError(.badURL))
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 200: break
            case 401, 403: throw ProviderFetchError.invalidCredential
            case 429:
                context.cache.deferRequests(retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
                throw ProviderFetchError.rateLimited
            default: throw ProviderFetchError.parsingError("HTTP \(http.statusCode)")
            }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let withFractional = ISO8601DateFormatter()
            withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = withFractional.date(from: string) { return date }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unparseable date: \(string)")
        }

        let usage: ClaudeOAuthUsageResponse
        do {
            usage = try decoder.decode(ClaudeOAuthUsageResponse.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("OAuth decode failed: \(error.localizedDescription)")
        }

        // The profile endpoint shares Anthropic's tight OAuth request budget.
        // Credential metadata is normally sufficient for the plan, so the
        // second authenticated request is only made when the plan is unknown
        // or this token has not been profiled yet — once per token, and a
        // token from a `/login` to another account is a new token.
        var plan = resolveClaudePlanInfo(
            allowKeychainLookup: allowKeychainPlanLookup,
            store: context.keychainStore
        )
        var accountFingerprint = context.cache.cachedFingerprint(forToken: token)
        var organizationID = context.cache.cachedOrganizationID(forToken: token)
        if plan == nil || accountFingerprint == nil || organizationID == nil,
           let profile = await fetchOAuthProfile(token: token) {
            if plan == nil { plan = profile.plan }
            if let fingerprint = profile.accountFingerprint {
                accountFingerprint = fingerprint
                context.cache.storeFingerprint(fingerprint, forToken: token)
            }
            if let id = profile.organizationID, UUID(uuidString: id) != nil {
                organizationID = id
                context.cache.storeOrganizationID(id, forToken: token)
            }
        }
        let creditOrganizationID = organizationID
        async let prepaidBalance = ClaudePrepaidCreditsClient().fetchBalance(token: token, organizationID: creditOrganizationID)

        let fableWeeklyWindow = usage.fableWeeklyWindow

        // Targeted diagnostic: one-shot dump of plan + per-model field state
        // so we can tell, on any build, exactly why the Fable/Opus meters
        // do or don't render. Prints once per process launch.
        ClaudeModelLimitDiagnostics.shared.logOnce(
            plan: plan,
            fable: fableWeeklyWindow,
            sonnet: usage.sevenDaySonnet,
            opus: usage.sevenDayOpus
        )

        var windows: [QuotaWindow] = []
        if let w = usage.fiveHour, let utilization = w.utilization {
            windows.append(QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: utilization,
                total: 100,
                resetDate: w.resetAt,
                unit: "%",
                subtitle: "5-hour rolling window"
            ))
        }
        if let w = usage.sevenDay, let utilization = w.utilization {
            windows.append(QuotaWindow(
                label: "Weekly",
                windowKind: .weekly,
                used: utilization,
                total: 100,
                resetDate: w.resetAt,
                unit: "%",
                subtitle: "7-day rolling window"
            ))
        }
        // Max-plan tokens get additional weekly caps for specific models.
        // The live response shape is the source of truth: if Anthropic sends
        // utilization, show the meter even when `resets_at` is absent.
        if let fableWindow = ClaudeOAuthModelWindowMapper.fableQuotaWindow(
            from: fableWeeklyWindow
        ) {
            windows.append(fableWindow)
        }
        if let opusWindow = ClaudeOAuthModelWindowMapper.quotaWindow(
            label: "Opus",
            subtitle: "Opus 7-day rolling window",
            from: usage.sevenDayOpus
        ) {
            windows.append(opusWindow)
        }

        var stats: [QuotaStat] = []
        let modelWindows: [(String, ClaudeOAuthWindow?)] = [
            ("Opus 7d", usage.sevenDayOpus),
            ("Fable 7d", fableWeeklyWindow),
            ("OAuth Apps 7d", usage.sevenDayOAuthApps)
        ]
        for (label, window) in modelWindows {
            if let w = window, let utilization = w.utilization {
                stats.append(QuotaStat(
                    label: label,
                    value: utilization,
                    unit: "%",
                    subtitle: "Model-specific weekly utilization"
                ))
            }
        }

        var balances = ClaudeUsageCreditMapper.extraUsageBalances(from: usage.extraUsage)
        if let prepaid = await prepaidBalance {
            balances.insert(prepaid, at: 0)
        }

        return QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude Code",
            planName: plan?.displayName ?? "Claude Code",
            windows: windows,
            stats: stats,
            balances: balances,
            fetchState: .success,
            fetchedAt: Date(),
            accountSlot: context.account.slot,
            accountFingerprint: accountFingerprint
        )
    }

    private func fetchOAuthProfile(token: String) async -> ClaudeOAuthProfileInfo? {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/profile") else {
            return nil
        }

        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                print("[ClaudeProvider] OAuth profile unavailable; retaining credential plan metadata")
                return nil
            }

            let profile = try JSONDecoder().decode(ClaudeOAuthProfileResponse.self, from: data)
            return ClaudeOAuthProfileInfo(plan: profile.planInfo, accountFingerprint: profile.accountFingerprint,
                                          organizationID: profile.organization?.uuid)
        } catch {
            print("[ClaudeProvider] OAuth profile lookup failed; retaining credential plan metadata")
            return nil
        }
    }
}

struct ClaudeHeatmapEventBucketer {
    static let defaultRetentionDays = 35

    static func events(
        from records: [ClaudeUsageRecord],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        bucketing(
            records.map {
                UsageEvent(timestamp: $0.timestamp, tokens: $0.tokens, model: "Claude", type: .bucket)
            },
            now: now,
            calendar: calendar,
            retentionDays: retentionDays
        )
    }

    /// Folds arbitrary usage events onto the same 2-hour grid the transcript
    /// scan produces, so a second source of Claude usage can be merged against
    /// that scan *by key* rather than concatenated onto it.
    static func bucketing(
        _ events: [UsageEvent],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        let horizon = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        var tokenTotals: [ClaudeHeatmapBucketKey: Double] = [:]
        var bucketStarts: [ClaudeHeatmapBucketKey: Date] = [:]

        for event in events where event.timestamp >= horizon {
            let key = ClaudeHeatmapBucketKey(date: event.timestamp, calendar: calendar)
            tokenTotals[key, default: 0] += event.tokens ?? 0
            bucketStarts[key] = key.bucketStart(calendar: calendar)
        }

        return tokenTotals.compactMap { key, tokens in
            guard let bucketStart = bucketStarts[key], tokens > 0 else { return nil }
            return UsageEvent(
                timestamp: bucketStart,
                tokens: tokens,
                model: "Claude",
                type: .bucket
            )
        }
        .sorted { $0.timestamp > $1.timestamp }
    }
}

struct ClaudeHeatmapEventHistory {
    static func merged(
        current: [UsageEvent],
        previous: [UsageEvent],
        now: Date = Date(),
        retentionDays: Int = ClaudeHeatmapEventBucketer.defaultRetentionDays
    ) -> [UsageEvent] {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        var eventsByBucket: [ClaudeHeatmapHistoryKey: UsageEvent] = [:]

        for event in previous where event.timestamp >= cutoff {
            eventsByBucket[ClaudeHeatmapHistoryKey(event: event)] = event
        }

        for event in current where event.timestamp >= cutoff {
            let key = ClaudeHeatmapHistoryKey(event: event)
            guard let existing = eventsByBucket[key] else {
                eventsByBucket[key] = event
                continue
            }

            if (event.tokens ?? 0) >= (existing.tokens ?? 0) {
                eventsByBucket[key] = event
            }
        }

        return eventsByBucket.values.sorted { $0.timestamp > $1.timestamp }
    }

    /// Folds TaskWraith's `usage.json` rows into an existing bucket list.
    ///
    /// TaskWraith drives the `claude` CLI, so the runs it reports are the same
    /// runs the transcript scan already counted — appending one list to the
    /// other counts that usage twice, and because `UsageEvent` mints a fresh
    /// `id` per construction the copies never compare equal, so re-appending on
    /// every refresh grew the list without bound (it had reached 44 copies of
    /// every row). Bucketing both sides onto one grid and keeping the larger
    /// side per bucket adds nothing where the transcript already saw the run,
    /// still recovers runs whose transcript was cleaned up along with its
    /// temporary workspace, and is idempotent across refreshes.
    static func mergingAGBench(
        _ agbenchEvents: [UsageEvent],
        into events: [UsageEvent],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [UsageEvent] {
        guard !agbenchEvents.isEmpty else { return events }
        return merged(
            current: ClaudeHeatmapEventBucketer.bucketing(agbenchEvents, now: now, calendar: calendar),
            previous: events,
            now: now
        )
    }
}

private struct ClaudeHeatmapHistoryKey: Hashable {
    let timestamp: Date
    let model: String
    let type: UsageEvent.EventType

    init(event: UsageEvent) {
        timestamp = event.timestamp
        model = event.model ?? ""
        type = event.type
    }
}

private struct ClaudeHeatmapBucketKey: Hashable {
    let dayStart: Date
    let row: Int

    init(date: Date, calendar: Calendar) {
        dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        row = max(0, min(11, hour / 2))
    }

    func bucketStart(calendar: Calendar) -> Date {
        calendar.date(byAdding: .hour, value: row * 2, to: dayStart)
            ?? dayStart.addingTimeInterval(Double(row * 2) * 60 * 60)
    }
}

struct ClaudeCodeLocalStateReader: @unchecked Sendable {
    private let fileManager: FileManager
    // These caps bounded the cost of re-parsing every transcript on every
    // refresh. TelemetryParseCache removes that cost — an unchanged transcript
    // is never parsed twice — so they can be set for accuracy instead.
    //
    // They were expensive: a 512 KB tail dropped the early turns of any long
    // session, and selecting 64 newest + 3/day up to 160 files silently
    // excluded in-window transcripts once enough newer chats existed, which
    // made long-window totals drift down as new chats arrived. `nil` reads the
    // whole file; `nil` scan cap keeps every transcript in the window.
    private static let newestTranscriptFilesPerScan: Int? = nil
    private static let historicalTranscriptFilesPerDay = 3
    private static let maxTranscriptFilesPerScan: Int? = nil
    private static let maxTranscriptBytesPerFile: Int? = nil
    private static let parseCacheProvider = "claude"

    private static let iso8601WithFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(fileManager: FileManager) {
        self.fileManager = fileManager
    }

    func loadSnapshot(rootURL: URL) throws -> QuotaSnapshot {
        let projectsRoot = rootURL.appendingPathComponent("projects")
        let rootExists = fileManager.fileExists(atPath: rootURL.path)
        let projectsExists = fileManager.fileExists(atPath: projectsRoot.path)
        guard rootExists || projectsExists else {
            throw ProviderFetchError.notConfigured
        }

        let transcriptInfos = discoverTranscriptURLs(in: projectsExists ? projectsRoot : rootURL)
        guard !transcriptInfos.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let now = Date()
        let dayStart = now.addingTimeInterval(-24 * 60 * 60)
        let weekStart = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let monthStart = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let heatmapStart = now.addingTimeInterval(-Double(ClaudeHeatmapEventBucketer.defaultRetentionDays) * 24 * 60 * 60)
        let recentTranscriptInfos = transcriptInfos.filter { $0.modificationDate >= heatmapStart }
        let eligibleInfos = recentTranscriptInfos.isEmpty ? [transcriptInfos[0]] : recentTranscriptInfos
        let scanInfos = plannedTranscriptScan(from: eligibleInfos)
        let byteBudget = Self.maxTranscriptBytesPerFile.map { "max \($0 / 1024) KB each" } ?? "whole file"
        print(
            "[ClaudeProvider] Scanning \(scanInfos.count) of \(eligibleInfos.count) eligible transcripts "
                + "(\(byteBudget))"
        )

        var latestSessionURL: URL?
        var latestSessionDate = Date.distantPast
        var currentSessionTokens: Double = 0
        var dayTokens: Double = 0
        var weekTokens: Double = 0
        var monthTokens: Double = 0
        var latestActivity = Date.distantPast
        var heatmapRecords: [ClaudeUsageRecord] = []
        let metadata = loadMetadata(rootURL: rootURL)

        // Resuming or forking a chat rewrites the whole prior transcript into a
        // new file, so the same API call legitimately appears in several of
        // them. Per-file dedupe cannot see that; this can. It matters more now
        // that the scan covers every transcript rather than a recent subset.
        var seenCallsAcrossTranscripts = Set<String>()

        // Bounded to the transcripts actually in the scan window; chats that
        // rotate out of it stop being looked up.
        TelemetryParseCache.shared.prune(
            provider: Self.parseCacheProvider,
            keepingNewest: max(scanInfos.count * 2, 512)
        )

        for transcriptInfo in scanInfos {
            let transcriptURL = transcriptInfo.url
            let fileDate = transcriptInfo.modificationDate
            let allRecords = (try? readUsageRecords(from: transcriptURL)) ?? []
            let records = allRecords.filter { record in
                guard let identity = record.callIdentity else { return true }
                return seenCallsAcrossTranscripts.insert(identity).inserted
            }
            guard !records.isEmpty else { continue }

            let transcriptTokens = records.reduce(0.0) { $0 + $1.tokens }
            if fileDate > latestSessionDate {
                latestSessionDate = fileDate
                latestSessionURL = transcriptURL
                currentSessionTokens = transcriptTokens
            }

            for record in records {
                heatmapRecords.append(record)

                if record.timestamp >= dayStart {
                    dayTokens += record.tokens
                }
                if record.timestamp >= weekStart {
                    weekTokens += record.tokens
                }
                if record.timestamp >= monthStart {
                    monthTokens += record.tokens
                }
            }

            if let recordDate = records.map(\.timestamp).max(), recordDate > latestActivity {
                latestActivity = recordDate
            }
        }

        // No-op unless this scan parsed a transcript it hadn't seen before.
        TelemetryParseCache.shared.persist()

        guard latestSessionURL != nil else {
            throw ProviderFetchError.notConfigured
        }

        let windows = [
            QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: currentSessionTokens,
                total: nil,
                resetDate: nil,
                unit: "tok",
                subtitle: "Local Claude Code transcript"
            ),
            QuotaWindow(
                label: "Weekly",
                windowKind: .weekly,
                used: weekTokens,
                total: nil,
                resetDate: nil,
                unit: "tok",
                subtitle: "Aggregated local Claude Code usage"
            )
        ]

        var stats = [
            QuotaStat(label: "24H Tokens", value: dayTokens, unit: "tok"),
            QuotaStat(label: "7D Tokens", value: weekTokens, unit: "tok"),
            QuotaStat(label: "30D Tokens", value: monthTokens, unit: "tok")
        ]
        var signals: [QuotaSignal] = []

        if let metadata {
            if let firstStartTime = metadata.firstStartTime {
                let ageDays = max(0, now.timeIntervalSince(firstStartTime) / 86_400)
                stats.append(
                    QuotaStat(
                        label: "Claude Install Age",
                        value: ageDays,
                        unit: "days",
                        subtitle: "Since local Claude setup was first recorded"
                    )
                )
            }

            if let projectCount = metadata.projectCount {
                stats.append(
                    QuotaStat(
                        label: "Tracked Projects",
                        value: Double(projectCount),
                        unit: "projects",
                        subtitle: "Projects remembered in local Claude config"
                    )
                )
            }

            if let trustedProjectCount = metadata.trustedProjectCount {
                stats.append(
                    QuotaStat(
                        label: "Trusted Projects",
                        value: Double(trustedProjectCount),
                        unit: "projects",
                        subtitle: "Projects with trust already granted"
                    )
                )
            }

            if let mcpContextCount = metadata.mcpContextCount {
                stats.append(
                    QuotaStat(
                        label: "MCP Context URIs",
                        value: Double(mcpContextCount),
                        unit: "uris",
                        subtitle: "Context URIs cached across Claude projects"
                    )
                )
            }

            if let enabledMCPServerCount = metadata.enabledMCPServerCount {
                stats.append(
                    QuotaStat(
                        label: "Enabled MCP Servers",
                        value: Double(enabledMCPServerCount),
                        unit: "servers",
                        subtitle: "Locally enabled project MCP entries"
                    )
                )
            }

            if let planDocumentCount = metadata.planDocumentCount {
                stats.append(
                    QuotaStat(
                        label: "Saved Plans",
                        value: Double(planDocumentCount),
                        unit: "docs",
                        subtitle: "Markdown planning docs under `.claude/plans`"
                    )
                )
            }

            if let backupCount = metadata.backupCount {
                stats.append(
                    QuotaStat(
                        label: "Config Backups",
                        value: Double(backupCount),
                        unit: "files",
                        subtitle: "Backups of local Claude config"
                    )
                )
            }

            if let userID = metadata.userID, !userID.isEmpty {
                signals.append(
                    QuotaSignal(
                        kind: .unexpectedRecovery,
                        title: "Local Claude profile detected",
                        message: "Using local Claude profile ID \(userID.prefix(8))... from the user-controlled config on disk.",
                        severity: .info,
                        detectedAt: now
                    )
                )
            }

            if let disabledReason = metadata.cachedExtraUsageDisabledReason, !disabledReason.isEmpty {
                signals.append(
                    QuotaSignal(
                        kind: .unexpectedRecovery,
                        title: "Extra usage currently disabled",
                        message: "Claude's local config reports the cached reason `\(disabledReason)`.",
                        severity: .info,
                        detectedAt: now
                    )
                )
            }
        }

        let planName = rootURL.lastPathComponent.isEmpty ? "Claude Code" : "Claude Code"
        let fetchedAt = latestActivity > .distantPast ? latestActivity : now
        let heatmapEvents = ClaudeHeatmapEventBucketer.events(from: heatmapRecords, now: now)

        return QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude Code",
            planName: planName,
            windows: windows,
            stats: stats,
            signals: signals,
            events: heatmapEvents,
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }

    private func loadMetadata(rootURL: URL) -> ClaudeLocalMetadata? {
        let configURL = rootURL.deletingLastPathComponent().appendingPathComponent("\(rootURL.lastPathComponent).json")
        let plansURL = rootURL.appendingPathComponent("plans")
        let backupsURL = rootURL.appendingPathComponent("backups")

        var metadata = ClaudeLocalMetadata()
        var hasMetadata = false

        if let configData = try? Data(contentsOf: configURL),
           let json = (try? JSONSerialization.jsonObject(with: configData)) as? [String: Any] {
            metadata.userID = nonEmptyString(json["userID"])
            metadata.firstStartTime = parseTimestamp(nonEmptyString(json["firstStartTime"]))
            metadata.cachedExtraUsageDisabledReason = nonEmptyString(json["cachedExtraUsageDisabledReason"])

            if let projects = json["projects"] as? [String: Any] {
                metadata.projectCount = projects.count
                metadata.trustedProjectCount = projects.values.reduce(into: 0) { partialResult, value in
                    guard let project = value as? [String: Any] else { return }
                    if (project["hasTrustDialogAccepted"] as? Bool) == true {
                        partialResult += 1
                    }
                }
                metadata.mcpContextCount = projects.values.reduce(into: 0) { partialResult, value in
                    guard let project = value as? [String: Any],
                          let contexts = project["mcpContextUris"] as? [Any] else { return }
                    partialResult += contexts.count
                }
                metadata.enabledMCPServerCount = projects.values.reduce(into: 0) { partialResult, value in
                    guard let project = value as? [String: Any],
                          let servers = project["enabledMcpjsonServers"] as? [Any] else { return }
                    partialResult += servers.count
                }
            }

            hasMetadata = true
        }

        if let planDocumentCount = countFiles(in: plansURL, matchingExtension: "md") {
            metadata.planDocumentCount = planDocumentCount
            hasMetadata = true
        }

        if let backupCount = countFiles(in: backupsURL, matchingPrefix: ".claude.json.backup") {
            metadata.backupCount = backupCount
            hasMetadata = true
        }

        return hasMetadata ? metadata : nil
    }

    private func discoverTranscriptURLs(in root: URL) -> [ClaudeTranscriptInfo] {
        var urls: [ClaudeTranscriptInfo] = []
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return urls
        }

        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "jsonl" {
                let fileDate = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
                urls.append(ClaudeTranscriptInfo(url: url, modificationDate: fileDate))
            }
        }

        return urls.sorted { lhs, rhs in
            lhs.modificationDate > rhs.modificationDate
        }
    }

    private func plannedTranscriptScan(from infos: [ClaudeTranscriptInfo]) -> [ClaudeTranscriptInfo] {
        guard let maxFiles = Self.maxTranscriptFilesPerScan,
              let newestFiles = Self.newestTranscriptFilesPerScan,
              infos.count > maxFiles else {
            return infos
        }

        var selected = Array(infos.prefix(newestFiles))
        var selectedPaths = Set(selected.map { $0.url.path })
        let calendar = Calendar.current
        var selectedPerDay: [Date: Int] = [:]

        for info in selected {
            selectedPerDay[calendar.startOfDay(for: info.modificationDate), default: 0] += 1
        }

        for info in infos {
            guard selected.count < maxFiles else { break }
            guard !selectedPaths.contains(info.url.path) else { continue }

            let day = calendar.startOfDay(for: info.modificationDate)
            guard selectedPerDay[day, default: 0] < Self.historicalTranscriptFilesPerDay else {
                continue
            }

            selected.append(info)
            selectedPaths.insert(info.url.path)
            selectedPerDay[day, default: 0] += 1
        }

        return selected
    }

    /// Transcripts are append-only, so a parsed one stays valid until its mtime
    /// or size moves. Caching per file is what makes reading them whole — and
    /// reading all of them — affordable on a periodic refresh.
    private func readUsageRecords(from url: URL) throws -> [ClaudeUsageRecord] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modifiedAt = (attributes?[.modificationDate] as? Date) ?? .distantPast
        let size = (attributes?[.size] as? Int) ?? 0

        if let cached = TelemetryParseCache.shared.value(
            [ClaudeUsageRecord].self,
            provider: Self.parseCacheProvider,
            path: url.path,
            modifiedAt: modifiedAt,
            size: size
        ) {
            return cached
        }

        let records = try ClaudeJSONLUsageRecordReader.readUsageRecords(
            from: url,
            maxBytes: Self.maxTranscriptBytesPerFile,
            parseTimestamp: parseTimestamp(_:)
        )
        TelemetryParseCache.shared.store(
            records,
            provider: Self.parseCacheProvider,
            path: url.path,
            modifiedAt: modifiedAt,
            size: size
        )
        return records
    }

    private func parseTimestamp(_ string: String?) -> Date? {
        guard let string else { return nil }
        if let date = Self.iso8601WithFractionalSeconds.date(from: string) {
            return date
        }
        let fallback = ISO8601DateFormatter()
        fallback.formatOptions = [.withInternetDateTime]
        return fallback.date(from: string)
    }

    private func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func countFiles(in directoryURL: URL, matchingExtension pathExtension: String) -> Int? {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        return contents.filter { $0.pathExtension.lowercased() == pathExtension.lowercased() }.count
    }

    private func countFiles(in directoryURL: URL, matchingPrefix prefix: String) -> Int? {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return nil
        }

        return contents.filter { $0.lastPathComponent.hasPrefix(prefix) }.count
    }
}

struct ClaudeJSONLUsageRecordReader {
    private static let defaultChunkSize = 1024 * 1024

    static func readUsageRecords(
        from url: URL,
        chunkSize: Int = defaultChunkSize,
        maxBytes: Int? = nil,
        parseTimestamp: (String?) -> Date?
    ) throws -> [ClaudeUsageRecord] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        let byteLimit = maxBytes.map { UInt64(max(1, $0)) }
        let startOffset = byteLimit.map { endOffset > $0 ? endOffset - $0 : 0 } ?? 0
        try handle.seek(toOffset: startOffset)

        var records: [ClaudeUsageRecord] = []
        var seenUsageKeys = Set<String>()
        var buffer = Data()
        let readSize = max(4096, chunkSize)
        var discardLeadingPartialLine = startOffset > 0

        while let chunk = try handle.read(upToCount: readSize), !chunk.isEmpty {
            buffer.append(chunk)
            if discardLeadingPartialLine {
                guard let newline = buffer.firstIndex(of: 0x0A) else {
                    continue
                }
                buffer.removeSubrange(buffer.startIndex...newline)
                discardLeadingPartialLine = false
            }
            consumeCompleteLines(
                from: &buffer,
                records: &records,
                seenUsageKeys: &seenUsageKeys,
                parseTimestamp: parseTimestamp
            )
        }

        if !discardLeadingPartialLine, !buffer.isEmpty {
            autoreleasepool {
                appendUsageRecord(
                    from: buffer,
                    records: &records,
                    seenUsageKeys: &seenUsageKeys,
                    parseTimestamp: parseTimestamp
                )
            }
        }

        return records
    }

    private static func consumeCompleteLines(
        from buffer: inout Data,
        records: inout [ClaudeUsageRecord],
        seenUsageKeys: inout Set<String>,
        parseTimestamp: (String?) -> Date?
    ) {
        var lineStart = buffer.startIndex

        while lineStart < buffer.endIndex,
              let newline = buffer[lineStart..<buffer.endIndex].firstIndex(of: 0x0A) {
            let lineData = Data(buffer[lineStart..<newline])
            autoreleasepool {
                appendUsageRecord(
                    from: lineData,
                    records: &records,
                    seenUsageKeys: &seenUsageKeys,
                    parseTimestamp: parseTimestamp
                )
            }
            lineStart = buffer.index(after: newline)
        }

        if lineStart > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<lineStart)
        }
    }

    private static func appendUsageRecord(
        from lineData: Data,
        records: inout [ClaudeUsageRecord],
        seenUsageKeys: inout Set<String>,
        parseTimestamp: (String?) -> Date?
    ) {
        guard !lineData.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let timestamp = parseTimestamp(json["timestamp"] as? String) else {
            return
        }

        let usageObject = (json["usage"] as? [String: Any]) ?? (json["message"] as? [String: Any])?["usage"] as? [String: Any]
        guard let usageObject else { return }

        let tokens = tokenCount(from: usageObject)
        guard tokens > 0 else { return }

        // One assistant message spanning several content blocks is written as
        // one row per block, and every row repeats the SAME usage object — a
        // 12-tool-call turn writes 12 rows each restating the whole turn's
        // tokens. requestId + messageId identifies the single API call behind
        // them. The timestamp must stay OUT of the key: those rows differ by
        // sub-second write time, so including it meant the key never matched
        // and each block was billed in full (~2.2x over-count measured against
        // this machine's transcripts).
        let requestID = (json["requestId"] as? String) ?? ""
        let messageID = ((json["message"] as? [String: Any])?["id"] as? String) ?? ""
        let callIdentity = requestID.isEmpty && messageID.isEmpty
            ? "ts:\(timestamp.timeIntervalSince1970)"
            : "\(requestID)|\(messageID)"
        let dedupeKey = "\(callIdentity)|\(Int(tokens))"
        guard seenUsageKeys.insert(dedupeKey).inserted else { return }

        records.append(
            ClaudeUsageRecord(timestamp: timestamp, tokens: tokens, callIdentity: dedupeKey)
        )
    }

    private static func tokenCount(from usage: [String: Any]) -> Double {
        func number(_ key: String) -> Double {
            if let value = usage[key] as? Double { return value }
            if let value = usage[key] as? Int { return Double(value) }
            if let value = usage[key] as? NSNumber { return value.doubleValue }
            return 0
        }

        // Each JSONL line is a single API call, so cache fields are safe to include:
        // they are not repeated across lines and they do count toward Claude Code's rate limits.
        return number("input_tokens")
            + number("output_tokens")
            + number("cache_creation_input_tokens")
            + number("cache_read_input_tokens")
            + number("input_audio_tokens")
            + number("output_audio_tokens")
    }
}

struct ClaudeUsageRecord: Codable {
    let timestamp: Date
    let tokens: Double
    /// requestId+messageId of the API call this row came from, used to dedupe
    /// the same call across transcripts. Nil when the row carried neither id.
    let callIdentity: String?

    init(timestamp: Date, tokens: Double, callIdentity: String? = nil) {
        self.timestamp = timestamp
        self.tokens = tokens
        self.callIdentity = callIdentity
    }

    enum CodingKeys: String, CodingKey {
        case timestamp = "t"
        case tokens = "k"
        case callIdentity = "c"
    }
}

private struct ClaudeTranscriptInfo {
    let url: URL
    let modificationDate: Date
}

private struct ClaudeLocalMetadata {
    var userID: String?
    var firstStartTime: Date?
    var cachedExtraUsageDisabledReason: String?
    var projectCount: Int?
    var trustedProjectCount: Int?
    var mcpContextCount: Int?
    var enabledMCPServerCount: Int?
    var planDocumentCount: Int?
    var backupCount: Int?
}

