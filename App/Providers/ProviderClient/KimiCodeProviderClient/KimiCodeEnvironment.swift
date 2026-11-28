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
// MARK: - KimiCodeEnvironment
nonisolated struct KimiCodeEnvironment: Equatable {
    let oauthHost: String
    let baseURL: String
    /// The credential file's name without `.json`.
    let slot: String

    static let mainlandChina = KimiCodeEnvironment(
        oauthHost: mainlandOAuthHost,
        baseURL: mainlandBaseURL
    )
    static let global = KimiCodeEnvironment(
        oauthHost: "https://auth.kimi.ai",
        baseURL: "https://api.kimi.ai/coding/v1"
    )

    private static let mainlandOAuthHost = "https://auth.kimi.com"
    private static let mainlandBaseURL = "https://api.kimi.com/coding/v1"

    init(oauthHost: String, baseURL: String) {
        let oauthHost = Self.normalized(oauthHost)
        let baseURL = Self.normalized(baseURL)
        self.oauthHost = oauthHost
        self.baseURL = baseURL
        slot = Self.slot(oauthHost: oauthHost, baseURL: baseURL)
    }

    var credentialFileName: String { "\(slot).json" }
    var tokenURL: URL? { URL(string: "\(oauthHost)/api/oauth/token") }
    var usageURL: URL? { URL(string: "\(baseURL)/usages") }

    /// The deployment `config.toml` points the CLI at: its managed Kimi Code
    /// provider's `oauth_host` and `base_url`, each defaulting to kimi.com.
    /// `nil` when the file configures neither.
    ///
    /// The slot comes from those two values alone. The CLI stores the slot's
    /// name beside them, but ignores it whenever it disagrees.
    static func configured(inConfigTOML text: String) -> KimiCodeEnvironment? {
        let provider = KimiConfigTOML.managedKimiCodeProvider(in: text)
        guard provider.baseURL != nil || provider.oauthHost != nil else { return nil }
        return KimiCodeEnvironment(
            oauthHost: provider.oauthHost ?? mainlandOAuthHost,
            baseURL: provider.baseURL ?? mainlandBaseURL
        )
    }

    /// The known deployment whose sign-in the CLI saved most recently, for a
    /// config folder whose `config.toml` cannot be read.
    static func newestSignIn(inCredentialsDirectory directory: URL) -> KimiCodeEnvironment? {
        [mainlandChina, global]
            .compactMap { environment -> (KimiCodeEnvironment, Date)? in
                let url = directory.appendingPathComponent(environment.credentialFileName)
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                return (environment, modified ?? .distantPast)
            }
            .max { $0.1 < $1.1 }?
            .0
    }

    /// The known deployment a credential slot belongs to.
    static func known(slot: String) -> KimiCodeEnvironment? {
        [mainlandChina, global].first { $0.slot == slot }
    }

    /// The Kimi Code CLI's `resolveKimiCodeOAuthKey`, without its `oauth/`
    /// prefix: `kimi-code` for kimi.com, and otherwise `kimi-code-env-` plus
    /// the first 16 hex digits of SHA-256 over
    /// `JSON.stringify({ oauthHost, baseUrl })`.
    static func slot(oauthHost: String, baseURL: String) -> String {
        let oauthHost = normalized(oauthHost)
        let baseURL = normalized(baseURL)
        if oauthHost == mainlandOAuthHost, baseURL == mainlandBaseURL {
            return "kimi-code"
        }
        let key = "{\"oauthHost\":\(jsonString(oauthHost)),\"baseUrl\":\(jsonString(baseURL))}"
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "kimi-code-env-\(digest.prefix(16))"
    }

    private static func normalized(_ endpoint: String) -> String {
        var value = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    /// A JSON string literal as `JSON.stringify` writes it.
    private static func jsonString(_ value: String) -> String {
        var escaped = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            case "\u{08}": escaped += "\\b"
            case "\u{0C}": escaped += "\\f"
            default:
                if scalar.value < 0x20 {
                    escaped += String(format: "\\u%04x", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped + "\""
    }
}

/// A Kimi Code CLI sign-in: its token file, and the deployment it is for.
nonisolated struct KimiCodeSignIn: Equatable {
    let fileURL: URL
    let environment: KimiCodeEnvironment

    /// The CLI folder the token file sits in, e.g. `~/.kimi-code`.
    var configRoot: URL {
        let parent = fileURL.deletingLastPathComponent()
        return parent.lastPathComponent == "credentials"
            ? parent.deletingLastPathComponent()
            : parent
    }

    /// The sign-in the CLI uses now, found from a location Limit Counter
    /// was given: the CLI's folder, its `credentials` folder, or one of the
    /// token files in there.
    ///
    /// A token file inside a CLI folder is not taken at its word: after the
    /// CLI moves to a different deployment the old slot's file goes stale or
    /// disappears, so the folder's current slot wins whenever it has a file.
    static func locate(from url: URL) -> KimiCodeSignIn {
        if url.hasDirectoryPath {
            let credentials = url.lastPathComponent == "credentials"
                ? url
                : url.appendingPathComponent("credentials", isDirectory: true)
            let environment = currentEnvironment(
                configRoot: credentials.deletingLastPathComponent(),
                credentials: credentials
            )
            return KimiCodeSignIn(
                fileURL: credentials.appendingPathComponent(environment.credentialFileName),
                environment: environment
            )
        }

        let slot = url.deletingPathExtension().lastPathComponent
        let fileEnvironment = KimiCodeEnvironment.known(slot: slot)
        let credentials = url.deletingLastPathComponent()
        guard credentials.lastPathComponent == "credentials", isCLITokenFileName(url.lastPathComponent) else {
            return KimiCodeSignIn(fileURL: url, environment: fileEnvironment ?? .mainlandChina)
        }

        let current = currentEnvironment(
            configRoot: credentials.deletingLastPathComponent(),
            credentials: credentials
        )
        let currentFile = credentials.appendingPathComponent(current.credentialFileName)
        if currentFile != url,
           !FileManager.default.fileExists(atPath: currentFile.path),
           FileManager.default.fileExists(atPath: url.path) {
            return KimiCodeSignIn(fileURL: url, environment: fileEnvironment ?? current)
        }
        return KimiCodeSignIn(fileURL: currentFile, environment: current)
    }

    /// Whether a file name is one of the CLI's token slots.
    static func isCLITokenFileName(_ name: String) -> Bool {
        name.hasPrefix("kimi-code") && name.hasSuffix(".json")
    }

    private static func currentEnvironment(configRoot: URL, credentials: URL) -> KimiCodeEnvironment {
        if let text = try? String(
            contentsOf: configRoot.appendingPathComponent("config.toml"),
            encoding: .utf8
        ),
           let configured = KimiCodeEnvironment.configured(inConfigTOML: text) {
            return configured
        }
        return KimiCodeEnvironment.newestSignIn(inCredentialsDirectory: credentials) ?? .mainlandChina
    }
}

/// Reads the few `config.toml` strings that choose Kimi Code's deployment.
///
/// Not a TOML parser: it follows table headers, dotted keys, one-level inline
/// tables and plain strings, and steps over multi-line strings and arrays so
/// their contents are never mistaken for tables.
nonisolated enum KimiConfigTOML {
    struct ManagedProvider: Equatable {
        var baseURL: String?
        var oauthHost: String?
    }

    private static let providerPath = ["providers", "managed:kimi-code"]

    static func managedKimiCodeProvider(in text: String) -> ManagedProvider {
        var provider = ManagedProvider()
        var table: [String] = []
        var multilineStringDelimiter: String?
        var openBrackets = 0

        for rawLine in text.components(separatedBy: .newlines) {
            if let delimiter = multilineStringDelimiter {
                if rawLine.contains(delimiter) {
                    multilineStringDelimiter = nil
                }
                continue
            }
            if openBrackets > 0 {
                openBrackets += bracketBalance(rawLine)
                continue
            }

            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            if line.hasPrefix("[") {
                // `[[...]]` starts an array of tables: nothing read here.
                table = line.hasPrefix("[[") ? ["[["] : headerPath(line)
                continue
            }
            guard let equals = firstIndexOutsideQuotes(of: "=", in: line) else {
                continue
            }

            let key = table + dottedKey(String(line[..<equals]))
            let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            for delimiter in ["\"\"\"", "'''"] where value.hasPrefix(delimiter) {
                if !value.dropFirst(3).contains(delimiter) {
                    multilineStringDelimiter = delimiter
                }
            }
            if multilineStringDelimiter != nil {
                continue
            }
            if value.hasPrefix("[") {
                openBrackets = bracketBalance(value)
                continue
            }
            if value.hasPrefix("{") {
                for (innerKey, innerValue) in inlineTable(value) {
                    record(innerValue, at: key + innerKey, in: &provider)
                }
                continue
            }
            if let string = stringValue(value) {
                record(string, at: key, in: &provider)
            }
        }
        return provider
    }

    private static func record(_ value: String, at key: [String], in provider: inout ManagedProvider) {
        switch key {
        case providerPath + ["base_url"]:
            provider.baseURL = value
        case providerPath + ["oauth", "oauth_host"]:
            provider.oauthHost = value
        default:
            break
        }
    }

    private static func headerPath(_ line: String) -> [String] {
        guard let close = firstIndexOutsideQuotes(of: "]", in: line) else { return [] }
        return dottedKey(String(line[line.index(after: line.startIndex)..<close]))
    }

    /// `providers."managed:kimi-code".oauth` → its parts, quotes removed.
    private static func dottedKey(_ key: String) -> [String] {
        splitOutsideQuotes(key, on: ".").map {
            let part = $0.trimmingCharacters(in: .whitespaces)
            return stringValue(part) ?? part
        }
    }

    /// The `key = value` pairs of an inline table such as
    /// `{ storage = "file", oauth_host = "https://auth.kimi.ai" }`.
    private static func inlineTable(_ value: String) -> [([String], String)] {
        guard let close = value.lastIndex(of: "}") else { return [] }
        let body = String(value[value.index(after: value.startIndex)..<close])
        return splitOutsideQuotes(body, on: ",").compactMap { pair in
            guard let equals = firstIndexOutsideQuotes(of: "=", in: pair),
                  let string = stringValue(
                    String(pair[pair.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                  ) else {
                return nil
            }
            return (dottedKey(String(pair[..<equals])), string)
        }
    }

    /// A basic (`"…"`) or literal (`'…'`) string at the start of `value`.
    private static func stringValue(_ value: String) -> String? {
        if value.hasPrefix("'") {
            let body = value.dropFirst()
            guard let close = body.firstIndex(of: "'") else { return nil }
            return String(body[..<close])
        }
        guard value.hasPrefix("\"") else { return nil }

        var result = ""
        var escaping = false
        for character in value.dropFirst() {
            if escaping {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                default: result.append(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else if character == "\"" {
                return result
            } else {
                result.append(character)
            }
        }
        return nil
    }

    /// How many more `[` than `]` a line opens, outside strings and comments.
    private static func bracketBalance(_ line: String) -> Int {
        var balance = 0
        scanOutsideQuotes(line) { character, _ in
            if character == "[" { balance += 1 }
            if character == "]" { balance -= 1 }
            return character == "#"
        }
        return balance
    }

    private static func firstIndexOutsideQuotes(of target: Character, in text: String) -> String.Index? {
        var found: String.Index?
        scanOutsideQuotes(text) { character, index in
            if character == target {
                found = index
                return true
            }
            return false
        }
        return found
    }

    private static func splitOutsideQuotes(_ text: String, on separator: Character) -> [String] {
        var parts: [String] = []
        var start = text.startIndex
        scanOutsideQuotes(text) { character, index in
            if character == separator {
                parts.append(String(text[start..<index]))
                start = text.index(after: index)
            }
            return false
        }
        parts.append(String(text[start...]))
        return parts
    }

    /// Calls `visit` for each character outside a quoted string until it
    /// returns `true`.
    private static func scanOutsideQuotes(
        _ text: String,
        _ visit: (Character, String.Index) -> Bool
    ) {
        var quote: Character?
        var escaping = false
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                if escaping {
                    escaping = false
                } else if open == "\"", character == "\\" {
                    escaping = true
                } else if character == open {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if visit(character, index) {
                return
            }
            index = text.index(after: index)
        }
    }
}

nonisolated struct KimiWebSessionTokens: Equatable {
    let accessToken: String
    let refreshToken: String?
}

nonisolated struct KimiWebMonthlyUsageReading: Equatable {
    let usedPercent: Double
    let resetDate: Date?
}

/// Kimi Code's rolling 5-hour window as the kimi.ai account page shows it
/// ("5-hour usage · Code"), read from `BillingService/GetUsages`.
nonisolated struct KimiWebFiveHourUsageReading: Equatable {
    let usedPercent: Double
    let resetDate: Date?
}

/// What one pass over the web session read. Either half is `nil` when it
/// was not asked for or Kimi did not answer it.
nonisolated struct KimiWebUsageReading: Equatable {
    var monthly: KimiWebMonthlyUsageReading?
    var fiveHour: KimiWebFiveHourUsageReading?
}

nonisolated enum KimiWebMembershipParser {
    /// The `FEATURE_CODING` entry of a `GetUsages` reply, shaped
    /// `{ usages: [{ scope, detail, limits: [{ window, detail }] }] }`; its
    /// 300-minute `limits` entry is the 5-hour window.
    static func fiveHourUsage(from data: Data) -> KimiWebFiveHourUsageReading? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usages = payload["usages"] as? [[String: Any]] else {
            return nil
        }
        let coding = usages.first { string($0["scope"]) == "FEATURE_CODING" }
            ?? (usages.count == 1 ? usages.first : nil)
        guard let coding,
              let reading = KimiLimitsParser.fiveHour(inLimits: coding["limits"]) else {
            return nil
        }
        return KimiWebFiveHourUsageReading(usedPercent: reading.percent, resetDate: reading.resetDate)
    }

    static func monthlyUsage(from data: Data) -> KimiWebMonthlyUsageReading? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let balance = dictionary(payload["subscription_balance"])
                ?? dictionary(payload["subscriptionBalance"]) else {
            return nil
        }

        // Kimi's own web client treats an omitted proto default as zero at the
        // start of a fresh subscription cycle.
        let rawRatio = number(balance["amount_used_ratio"] ?? balance["amountUsedRatio"]) ?? 0
        let usedPercent = rawRatio <= 1 ? rawRatio * 100 : rawRatio
        let resetDate = date(balance["expire_time"] ?? balance["expireTime"])
        return KimiWebMonthlyUsageReading(
            usedPercent: min(max(usedPercent, 0), 100),
            resetDate: resetDate
        )
    }

    static func refreshedTokens(from data: Data, previousRefreshToken: String?) -> KimiWebSessionTokens? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = string(payload["access_token"] ?? payload["accessToken"]) else {
            return nil
        }
        return KimiWebSessionTokens(
            accessToken: accessToken,
            refreshToken: string(payload["refresh_token"] ?? payload["refreshToken"])
                ?? previousRefreshToken
        )
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func date(_ value: Any?) -> Date? {
        if let value = value as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: value) { return date }
            if let date = ISO8601DateFormatter().date(from: value) { return date }
            if let seconds = Double(value) { return epochDate(seconds) }
        }
        if let value = number(value) {
            return epochDate(value)
        }
        if let timestamp = value as? [String: Any],
           let seconds = number(timestamp["seconds"]) {
            return epochDate(seconds)
        }
        return nil
    }

    private static func epochDate(_ value: Double) -> Date {
        Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1_000 : value)
    }
}

actor KimiWebCredentialStore {
    static let shared = KimiWebCredentialStore()
    private let updateFields: @MainActor ([String: String], ProviderAccountKey) -> Bool

    init(updateFields: @escaping @MainActor ([String: String], ProviderAccountKey) -> Bool = {
        KeychainService.shared.updateExtraFields($0, for: $1)
    }) {
        self.updateFields = updateFields
    }

    func persist(_ tokens: KimiWebSessionTokens, for account: ProviderAccountKey) async -> Bool {
        var updates = ["kimiWebAccessToken": tokens.accessToken]
        if let refreshToken = tokens.refreshToken {
            updates["kimiWebRefreshToken"] = refreshToken
        }

        let persistedUpdates = updates
        let didPersist = await updateFields(persistedUpdates, account)
        if !didPersist {
            print("[KimiWebCredentialStore] Failed to persist rotated web-session tokens")
        }
        return didPersist
    }
}

actor KimiWebMembershipClient {
    /// kimi.ai's Connect gateway, which the account pages call.
    static let webAPIBase = "https://www.kimi.ai/apiv2"

    private let session: URLSession
    private let persistTokens: (KimiWebSessionTokens, ProviderAccountKey) async -> Bool
    /// The pair this client last renewed to, and the access token it
    /// replaced. A credential read before that renewal still carries the
    /// spent pair; presenting it again would fail, and the browser's copy of
    /// the session with it.
    private var renewals: [ProviderAccountKey: (replaced: String, tokens: KimiWebSessionTokens)] = [:]

    init(
        session: URLSession = .shared,
        persistTokens: ((KimiWebSessionTokens) async -> Bool)? = nil,
        persistAccountTokens: @escaping (KimiWebSessionTokens, ProviderAccountKey) async -> Bool = {
            await KimiWebCredentialStore.shared.persist($0, for: $1)
        }
    ) {
        self.session = session
        if let persistTokens {
            self.persistTokens = { tokens, _ in await persistTokens(tokens) }
        } else {
            self.persistTokens = persistAccountTokens
        }
    }

    /// Whether a kimi.ai web session is stored with this credential.
    nonisolated static func hasWebSession(_ credentials: ProviderCredential) -> Bool {
        guard let value = credentials.extraFields?["kimiWebAccessToken"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !value.isEmpty
    }

    func fetchMonthlyUsage(credentials: ProviderCredential) async throws -> KimiWebMonthlyUsageReading? {
        try await fetchUsage(credentials: credentials, monthly: true, fiveHour: false)?.monthly
    }

    /// Reads the asked-for windows with one access token, renewing it at most
    /// once for all of them: the refresh token rotates on use, so the two
    /// requests share one renewal rather than each spending its own.
    func fetchUsage(
        credentials: ProviderCredential,
        monthly: Bool,
        fiveHour: Bool
    ) async throws -> KimiWebUsageReading? {
        try await fetchUsageReport(credentials: credentials, monthly: monthly, fiveHour: fiveHour).reading
    }

    /// `fetchUsage`, plus why an asked-for half is missing, in words the
    /// card can show. Throws only when rotated tokens could not be saved.
    func fetchUsageReport(
        credentials: ProviderCredential,
        account: ProviderAccountKey = .primary(.kimi),
        monthly: Bool,
        fiveHour: Bool
    ) async throws -> KimiWebSessionOutcome {
        guard monthly || fiveHour else { return KimiWebSessionOutcome() }
        guard let accessToken = normalizedField("kimiWebAccessToken", credentials: credentials) else {
            return KimiWebSessionOutcome(failure: "no web session stored")
        }
        let refreshToken = normalizedField("kimiWebRefreshToken", credentials: credentials)
        var tokens = KimiWebSessionTokens(accessToken: accessToken, refreshToken: refreshToken)
        if let renewal = renewals[account], renewal.replaced == accessToken {
            tokens = renewal.tokens
        }

        var pass = await read(accessToken: tokens.accessToken, monthly: monthly, fiveHour: fiveHour)
        var renewalProblem: String?
        if pass.unauthorized {
            if let refreshed = await refresh(tokens: tokens) {
                tokens = refreshed
                guard await persistTokens(tokens, account) else {
                    KimiLog.error("kimi.ai web session: renewed, but the rotated tokens could not be saved to Keychain")
                    throw ProviderFetchError.credentialExpired(
                        "Kimi refreshed the browser session, but Limit Counter could not save the rotated tokens. Unlock Keychain and import the Kimi browser session again."
                    )
                }
                renewals[account] = (replaced: accessToken, tokens: refreshed)
                KimiLog.info("kimi.ai web session: renewed and saved the rotated tokens")
                pass = await read(accessToken: tokens.accessToken, monthly: monthly, fiveHour: fiveHour)
                if pass.unauthorized {
                    renewalProblem = "kimi.ai still answered 401 after renewing the session"
                }
            } else {
                renewalProblem = tokens.refreshToken == nil
                    ? "the session expired and has no refresh token; import the Kimi web session again"
                    : "the session expired and kimi.ai refused to renew it; import the Kimi web session again"
            }
        }
        var reading: KimiWebUsageReading? = pass.reading
        if reading?.monthly == nil, reading?.fiveHour == nil {
            reading = nil
        }
        let problems = ([renewalProblem] + pass.problems.map(Optional.some)).compactMap { $0 }
        let failure = problems.isEmpty ? nil : problems.joined(separator: "; ")
        if let failure {
            KimiLog.error("kimi.ai web session: \(failure)")
        }
        return KimiWebSessionOutcome(reading: reading, failure: failure)
    }

    private func read(
        accessToken: String,
        monthly: Bool,
        fiveHour: Bool
    ) async -> (reading: KimiWebUsageReading, unauthorized: Bool, problems: [String]) {
        var reading = KimiWebUsageReading()
        var unauthorized = false
        var problems: [String] = []
        if monthly {
            let response = await fetchStats(accessToken: accessToken)
            switch response?.statusCode {
            case 200?:
                reading.monthly = KimiWebMembershipParser.monthlyUsage(from: response!.data)
                KimiLog.info(
                    "\(Self.webAPIBase) GetSubscriptionStats: HTTP 200, shape \(KimiLog.redactedShape(of: response!.data))"
                )
                if reading.monthly == nil {
                    problems.append("GetSubscriptionStats answered without a subscription balance")
                }
            case 401?:
                unauthorized = true
                KimiLog.info("\(Self.webAPIBase) GetSubscriptionStats: HTTP 401")
            case let status?:
                KimiLog.error("\(Self.webAPIBase) GetSubscriptionStats: HTTP \(status)")
                problems.append("GetSubscriptionStats returned HTTP \(status)")
            case nil:
                problems.append("GetSubscriptionStats did not answer")
            }
        }
        if fiveHour {
            let response = await fetchCodingUsages(accessToken: accessToken)
            switch response?.statusCode {
            case 200?:
                reading.fiveHour = KimiWebMembershipParser.fiveHourUsage(from: response!.data)
                KimiLog.info(
                    "\(Self.webAPIBase) GetUsages: HTTP 200, shape \(KimiLog.redactedShape(of: response!.data)), "
                    + "5H \(reading.fiveHour.map { "\($0.usedPercent)% resets \($0.resetDate.map { ISO8601DateFormatter().string(from: $0) } ?? "?")" } ?? "not found")"
                )
                if reading.fiveHour == nil {
                    problems.append("GetUsages answered without a FEATURE_CODING 5-hour window")
                }
            case 401?:
                unauthorized = true
                KimiLog.info("\(Self.webAPIBase) GetUsages: HTTP 401")
            case let status?:
                KimiLog.error("\(Self.webAPIBase) GetUsages: HTTP \(status)")
                problems.append("GetUsages returned HTTP \(status)")
            case nil:
                problems.append("GetUsages did not answer")
            }
        }
        return (reading, unauthorized, problems)
    }

    /// The kimi.ai account page's "5-hour usage" comes from Kimi's billing
    /// gateway, scoped to Kimi Code.
    private func fetchCodingUsages(accessToken: String) async -> (statusCode: Int, data: Data)? {
        guard let url = URL(
            string: "\(Self.webAPIBase)/kimi.gateway.billing.v1.BillingService/GetUsages"
        ) else { return nil }
        var request = baseRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"scope":["FEATURE_CODING"]}"#.utf8)
        return await response(for: request)
    }

    private func fetchStats(accessToken: String) async -> (statusCode: Int, data: Data)? {
        guard let url = URL(
            string: "\(Self.webAPIBase)/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        ) else { return nil }
        var request = baseRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        return await response(for: request)
    }

    private func refresh(tokens: KimiWebSessionTokens) async -> KimiWebSessionTokens? {
        guard let refreshToken = tokens.refreshToken,
              let url = URL(string: "https://auth.kimi.ai/api/account.gateway.v1.AuthService/RefreshToken"),
              let body = try? JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken]) else {
            return nil
        }
        var request = baseRequest(url: url)
        request.httpBody = body
        let response = await response(for: request)
        KimiLog.info("kimi.ai RefreshToken: \(response.map { "HTTP \($0.statusCode)" } ?? "no answer")")
        guard let response, response.statusCode == 200 else {
            return nil
        }
        return KimiWebMembershipParser.refreshedTokens(
            from: response.data,
            previousRefreshToken: refreshToken
        )
    }

    private func baseRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        // These requests identify the selected account with its bearer token.
        // A cookie left by another account must not override that identity.
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("web", forHTTPHeaderField: "x-msh-platform")
        request.setValue("en-US", forHTTPHeaderField: "X-Language")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        return request
    }

    private func response(for request: URLRequest) async -> (statusCode: Int, data: Data)? {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            KimiLog.error(
                "kimi.ai \(request.url?.host ?? "?")\(request.url?.path ?? ""): \(KimiLog.describe(error))"
            )
            return nil
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            return nil
        }
        return (httpResponse.statusCode, data)
    }

    private func normalizedField(_ key: String, credentials: ProviderCredential) -> String? {
        guard let value = credentials.extraFields?[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

/// What the kimi.ai web session answered, and why an asked-for half is
/// missing when it is.
nonisolated struct KimiWebSessionOutcome {
    var reading: KimiWebUsageReading?
    var failure: String?

    /// This outcome with another pass's halves and reasons added.
    func adding(_ other: KimiWebSessionOutcome) -> KimiWebSessionOutcome {
        var combined = reading ?? KimiWebUsageReading()
        combined.monthly = combined.monthly ?? other.reading?.monthly
        combined.fiveHour = combined.fiveHour ?? other.reading?.fiveHour
        let failures = [failure, other.failure].compactMap { $0 }
        return KimiWebSessionOutcome(
            reading: combined.monthly == nil && combined.fiveHour == nil ? nil : combined,
            failure: failures.isEmpty ? nil : failures.joined(separator: "; ")
        )
    }
}
