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
// MARK: - ClaudeCodeSecurityToolReader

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
nonisolated struct ClaudeKeychainStore {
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
