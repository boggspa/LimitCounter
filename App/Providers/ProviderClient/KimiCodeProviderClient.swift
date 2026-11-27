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

private nonisolated final class KimiResumeOnce<T>: @unchecked Sendable {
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

public struct KimiProviderClient: AccountScopedProviderClient, ProviderPartialRefreshReporting {
    public let providerID: ProviderID = .kimi

    private let session: URLSession
    private let webMembershipClient: KimiWebMembershipClient
    /// Why the last snapshot was written without one of its sources.
    private let refreshWarnings = KimiRefreshWarnings()

    func takePartialRefreshWarning() async -> String? {
        await refreshWarnings.take()
    }

    /// How long Kimi Code may take before the snapshot is written from the
    /// web session alone. The web 5-hour read runs alongside it.
    private let codeWaitSeconds: TimeInterval
    /// The whole refresh stays under the sync coordinator's 20-second limit
    /// for the provider, leaving time to read local activity afterwards.
    private let refreshBudgetSeconds: TimeInterval

    public init(session: URLSession = .shared) {
        self.session = session
        self.webMembershipClient = KimiWebMembershipClient(
            session: session
        )
        self.codeWaitSeconds = 11
        self.refreshBudgetSeconds = 16
    }

    init(
        session: URLSession,
        persistWebSessionTokens: @escaping (KimiWebSessionTokens) async -> Bool,
        codeWaitSeconds: TimeInterval = 11,
        refreshBudgetSeconds: TimeInterval = 16
    ) {
        self.session = session
        self.webMembershipClient = KimiWebMembershipClient(
            session: session,
            persistTokens: persistWebSessionTokens
        )
        self.codeWaitSeconds = codeWaitSeconds
        self.refreshBudgetSeconds = refreshBudgetSeconds
    }

    init(
        session: URLSession,
        persistAccountWebSessionTokens: @escaping (KimiWebSessionTokens, ProviderAccountKey) async -> Bool
    ) {
        self.session = session
        self.webMembershipClient = KimiWebMembershipClient(
            session: session,
            persistAccountTokens: persistAccountWebSessionTokens
        )
        self.codeWaitSeconds = 11
        self.refreshBudgetSeconds = 16
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.kimi), userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        guard let credentials else { throw ProviderFetchError.notConfigured }
        await refreshWarnings.set(nil)

        // Kimi Code's API (CLI sign-in or Console key) and the kimi.ai web
        // session are independent sources, read side by side. A fault or a
        // stall in either must never stop the other from producing a
        // snapshot: until this was so, a Kimi CLI token renewal that failed
        // before its request aborted the whole refresh, and the card kept
        // its last snapshot for hours while the web session answered fine.
        let hasWebSession = KimiWebMembershipClient.hasWebSession(credentials)
        let webClient = webMembershipClient
        let deadline = Date().addingTimeInterval(refreshBudgetSeconds)
        let codeTask = Task { () -> Result<QuotaSnapshot, Error> in
            do {
                return .success(try await fetchCodeSnapshot(credentials: credentials))
            } catch {
                return .failure(error)
            }
        }
        let fiveHourTask = Task { () -> KimiWebSessionOutcome in
            guard hasWebSession else { return KimiWebSessionOutcome() }
            return await Self.webReport(webClient, credentials: credentials, account: account, monthly: false, fiveHour: true)
        }

        // No task is cancelled when its wait runs out: a token renewal in
        // flight must still persist its rotated token, or the next refresh
        // presents a spent one.
        let code = await KimiSourceWait.value(
            of: codeTask,
            within: min(codeWaitSeconds, deadline.timeIntervalSinceNow)
        ) ?? .failure(ProviderFetchError.parsingError(
            "Kimi Code did not answer within \(Int(codeWaitSeconds)) seconds."
        ))
        var web = await KimiSourceWait.value(of: fiveHourTask, within: deadline.timeIntervalSinceNow)
            ?? KimiWebSessionOutcome(failure: "kimi.ai did not answer in time")

        // Kimi Code's own monthly window is the signed-in account's, so the
        // browser session is only asked for one when Kimi Code has none,
        // including when Kimi Code did not answer at all. It is asked after
        // the 5-hour read so a renewal that read made is reused, not spent.
        let codeHasMonthly = (try? code.get())?.windows.contains { $0.windowKind == .monthly } ?? false
        if hasWebSession, !codeHasMonthly {
            let monthlyTask = Task {
                await Self.webReport(webClient, credentials: credentials, account: account, monthly: true, fiveHour: false)
            }
            let monthly = await KimiSourceWait.value(of: monthlyTask, within: deadline.timeIntervalSinceNow)
                ?? KimiWebSessionOutcome(failure: "kimi.ai did not answer the monthly reading in time")
            web = web.adding(monthly)
        }

        let assembled = try Self.assemble(code: code, web: web, webSessionStored: hasWebSession)
        await refreshWarnings.set(assembled.warning)

        // Best-effort augmentation: read local Kimi CLI session logs.
        // so per-turn activity events surface on the heatmap. Returns [] if
        // the sandbox denies the read (typical when the user only granted a
        // bookmark to `kimi-code.json` itself).
        let hasOwnFolder = credentials.normalizedCustomEndpoint.map { !$0.hasPrefix("http") } == true
            || credentials.kimiBookmarkData != nil
        let cliEvents = account.isPrimary || hasOwnFolder ? loadLocalKimiEvents(credentials: credentials) : []
        // Additional source: AGBench's unified usage.json tracks every
        // run the user invokes through TaskWraith, including Kimi runs.
        // For users who drive activity through AGBench this is the
        // richer signal (61 records vs whatever wire.jsonl has on its
        // own). No-op when the user hasn't granted the bookmark.
        let agbenchEvents = account.isPrimary ? AGBenchUsageReader.loadEvents(forProviderKey: "kimi") : []
        let combinedEvents = cliEvents + agbenchEvents
        let merged = mergeEvents(into: assembled.snapshot, events: combinedEvents)
        // Preserve historical events whose source `wire.jsonl` has aged
        // past the 30-day modification-date window in
        // `KimiLocalTranscriptReader`. Same fix as Claude.
        return enrichEventsWithHistory(
            merged.withAccount(slot: account.slot, label: nil, fingerprint: merged.accountFingerprint),
            account: account
        )
    }

    private static func webReport(
        _ client: KimiWebMembershipClient,
        credentials: ProviderCredential,
        account: ProviderAccountKey,
        monthly: Bool,
        fiveHour: Bool
    ) async -> KimiWebSessionOutcome {
        do {
            return try await client.fetchUsageReport(
                credentials: credentials,
                account: account,
                monthly: monthly,
                fiveHour: fiveHour
            )
        } catch {
            return KimiWebSessionOutcome(failure: KimiLog.describe(error))
        }
    }

    /// Combines what each source answered into one snapshot, plus the reason
    /// a source was missing (shown beside the fresh card) when a source that
    /// is set up failed. Throws only when neither source produced a reading.
    ///
    /// Kimi Code's monthly window is the signed-in account's and wins over
    /// the browser session's, which may belong to a different Kimi account.
    /// The web session's 5-hour reading wins over Kimi Code's: `/usages` has
    /// been seen to report 0% for a window Kimi had already closed.
    static func assemble(
        code: Result<QuotaSnapshot, Error>,
        web: KimiWebSessionOutcome,
        webSessionStored: Bool,
        now: Date = Date()
    ) throws -> (snapshot: QuotaSnapshot, warning: String?) {
        let reading = web.reading
        switch code {
        case .success(let apiSnapshot):
            let hasCodeMonthly = apiSnapshot.windows.contains { $0.windowKind == .monthly }
            var snapshot = hasCodeMonthly
                ? apiSnapshot
                : mergeMonthlyUsage(reading?.monthly, into: apiSnapshot)
            snapshot = mergeFiveHourUsage(reading?.fiveHour, into: snapshot)

            var warning: String?
            if webSessionStored, reading?.fiveHour == nil || (!hasCodeMonthly && reading?.monthly == nil) {
                let reason = web.failure ?? "no reading"
                warning = reading?.fiveHour == nil
                    ? "kimi.ai web session: \(reason). The 5H meter shows Kimi Code's reading."
                    : "kimi.ai web session: \(reason)."
            }
            KimiLog.info(
                "snapshot: 5H from \(reading?.fiveHour != nil ? "kimi.ai web session" : "Kimi Code"), "
                + "monthly from \(hasCodeMonthly ? "Kimi Code" : (reading?.monthly != nil ? "kimi.ai web session" : "nowhere"))"
            )
            if let warning { KimiLog.error(warning) }
            return (snapshot, warning)

        case .failure(let codeError):
            let codeReason = KimiLog.describe(codeError)
            guard let reading, reading.fiveHour != nil || reading.monthly != nil else {
                KimiLog.error(
                    "no snapshot: Kimi Code failed (\(codeReason)); "
                    + (webSessionStored ? "kimi.ai web session: \(web.failure ?? "no reading")" : "no kimi.ai web session stored")
                )
                throw codeError
            }
            var snapshot = QuotaSnapshot(
                providerID: .kimi,
                displayName: "Kimi Code",
                planName: nil,
                windows: [],
                fetchState: .success,
                fetchedAt: now
            )
            snapshot = mergeMonthlyUsage(reading.monthly, into: snapshot)
            snapshot = mergeFiveHourUsage(reading.fiveHour, into: snapshot)
            var warning = "Kimi Code: \(codeReason) Showing the kimi.ai web session's readings."
            if let webFailure = web.failure {
                warning += " kimi.ai web session: \(webFailure)."
            }
            KimiLog.error("snapshot from kimi.ai web session only: \(warning)")
            return (snapshot, warning)
        }
    }

    /// Kimi Code's own reading: the CLI sign-in or Console key, `/usages`
    /// and `/me`. Throws on any fault; `fetchSnapshot` decides what that
    /// means for the card.
    private func fetchCodeSnapshot(credentials: ProviderCredential) async throws -> QuotaSnapshot {
        let authorization: KimiAuthorization
        do {
            authorization = try await resolvedAuthorization(from: credentials)
        } catch {
            KimiLog.error("Kimi Code sign-in: \(KimiLog.describe(error))")
            throw error
        }
        let accessToken = authorization.accessToken
        guard !accessToken.isEmpty else { throw ProviderFetchError.notConfigured }

        let usageURL = try resolvedUsageURL(from: credentials, environment: authorization.environment)
        // The usage payload stopped naming the plan; `/me` beside it does.
        async let planName = fetchPlanName(
            from: usageURL.deletingLastPathComponent().appendingPathComponent("me"),
            accessToken: accessToken
        )
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            KimiLog.error("Kimi Code usages \(usageURL.host ?? "?"): \(KimiLog.describe(error))")
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }
        KimiLog.info("Kimi Code usages \(usageURL.host ?? "?")\(usageURL.path): HTTP \(httpResponse.statusCode)")

        switch httpResponse.statusCode {
        case 200..<300:
            return try KimiUsageNormalizer.snapshot(
                from: data,
                fetchedAt: Date(),
                planName: await planName
            )
        case 401, 403:
            throw ProviderFetchError.invalidCredential
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            throw ProviderFetchError.parsingError("Kimi usage endpoint returned HTTP \(httpResponse.statusCode).")
        }
    }

    /// Replaces Kimi Code's 5H window with the web session's, in the same
    /// place and shape, so snapshot readers see only the numbers change.
    private static func mergeFiveHourUsage(
        _ reading: KimiWebFiveHourUsageReading?,
        into snapshot: QuotaSnapshot
    ) -> QuotaSnapshot {
        guard let reading else { return snapshot }
        let fiveHourWindow = QuotaWindow(
            label: "5H",
            windowKind: .sliding,
            used: reading.usedPercent,
            total: 100,
            resetDate: reading.resetDate,
            unit: "%",
            subtitle: "Rolling 5h quota"
        )
        var windows = snapshot.windows
        if let index = windows.firstIndex(where: {
            $0.windowKind == .sliding || $0.label.caseInsensitiveCompare("5H") == .orderedSame
        }) {
            windows[index] = fiveHourWindow
        } else {
            windows.insert(fiveHourWindow, at: 0)
        }
        return QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            signals: snapshot.signals,
            events: snapshot.events,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }

    private static func mergeMonthlyUsage(
        _ reading: KimiWebMonthlyUsageReading?,
        into snapshot: QuotaSnapshot
    ) -> QuotaSnapshot {
        guard let reading else { return snapshot }
        let monthlyWindow = QuotaWindow(
            label: "Monthly",
            windowKind: .monthly,
            used: reading.usedPercent,
            total: 100,
            resetDate: reading.resetDate,
            unit: "%",
            subtitle: "Shared Kimi membership credits"
        )
        let windows = snapshot.windows.filter {
            $0.windowKind != .monthly && $0.label.caseInsensitiveCompare("Monthly") != .orderedSame
        } + [monthlyWindow]
        return QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            signals: snapshot.signals,
            events: snapshot.events,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }

    private func loadLocalKimiEvents(credentials: ProviderCredential) -> [UsageEvent] {
        let kimiRootURL = resolvedKimiRoot(from: credentials)
        let bookmarkData = credentials.kimiBookmarkData
            ?? credentials.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }

        var accessURL = kimiRootURL
        var didStartAccessing = false

        if let bookmarkData {
            #if os(macOS)
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                // If the bookmark was for `kimi-code.json`, walk up to the
                // Kimi config root so `sessions/` is reachable when (and only
                // when) the sandbox grants enclosing-directory access.
                if resolved.lastPathComponent.hasSuffix(".json") {
                    accessURL = resolved.deletingLastPathComponent().deletingLastPathComponent()
                } else if resolved.lastPathComponent == "credentials" {
                    accessURL = resolved.deletingLastPathComponent()
                } else {
                    accessURL = resolved
                }
                didStartAccessing = accessURL.startAccessingSecurityScopedResource()
            }
            #endif
        }

        defer {
            if didStartAccessing {
                accessURL.stopAccessingSecurityScopedResource()
            }
        }

        return KimiLocalTranscriptReader.loadEvents(kimiRootURL: accessURL)
    }

    /// Resolves the Kimi config root in a sandbox-aware way.
    /// Used as the fallback path before/after attempting bookmark resolution.
    private func resolvedKimiRoot(from credentials: ProviderCredential) -> URL {
        if let endpoint = credentials.normalizedCustomEndpoint, !endpoint.isEmpty {
            let url = URL(fileURLWithPath: endpoint)
            // If the credential points to `kimi-code.json`, navigate up to
            // the selected Kimi config root.
            return url.lastPathComponent.hasSuffix(".json")
                ? url.deletingLastPathComponent().deletingLastPathComponent()
                : url
        }

        let homePath = NSHomeDirectory()
        let realHome: String
        if let r = homePath.range(of: "/Library/Containers/") {
            realHome = String(homePath[..<r.lowerBound])
        } else {
            realHome = homePath
        }
        let home = URL(fileURLWithPath: realHome)
        let currentRoot = home.appendingPathComponent(".kimi-code")
        return FileManager.default.fileExists(atPath: currentRoot.path)
            ? currentRoot
            : home.appendingPathComponent(".kimi")
    }

    /// Returns a copy of `snapshot` with `events` attached (no-op when empty).
    private func mergeEvents(into snapshot: QuotaSnapshot, events: [UsageEvent]) -> QuotaSnapshot {
        guard !events.isEmpty else { return snapshot }
        let sorted = events.sorted { $0.timestamp > $1.timestamp }
        let capped = Array(sorted.prefix(1000))
        return QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: snapshot.windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            signals: snapshot.signals,
            events: capped,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }

    private func resolvedAuthorization(from credentials: ProviderCredential) async throws -> KimiAuthorization {
        if shouldUseOAuthFile(credentials) {
            return try await authorizationFromOAuthFile(credentials)
        }

        guard let token = credentials.normalizedAccessToken else {
            throw ProviderFetchError.notConfigured
        }
        return KimiAuthorization(accessToken: token, environment: nil)
    }

    private func shouldUseOAuthFile(_ credentials: ProviderCredential) -> Bool {
        if credentials.extraFields?["kimiAuthMode"] == "oauthFile" {
            return true
        }

        guard credentials.normalizedAccessToken == nil,
              let endpoint = credentials.normalizedCustomEndpoint else {
            return false
        }

        return KimiCodeSignIn.isCLITokenFileName(URL(fileURLWithPath: endpoint).lastPathComponent)
    }

    private func authorizationFromOAuthFile(_ credentials: ProviderCredential) async throws -> KimiAuthorization {
        guard let access = resolvedOAuthFileAccess(from: credentials) else {
            throw ProviderFetchError.notConfigured
        }

        let didStartAccessing = access.scopeURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                access.scopeURL.stopAccessingSecurityScopedResource()
            }
        }

        // Located inside the grant: the folder's `config.toml` says which
        // deployment, and so which token file, the CLI is using now.
        let selected = KimiCodeSignIn.locate(from: access.selectedURL)
        let migrated = migratedSignIn(from: selected)
        let signIn: KimiCodeSignIn
        if credentials.kimiBookmarkData == nil,
           let migrated,
           FileManager.default.isReadableFile(atPath: migrated.fileURL.path) {
            signIn = migrated
        } else {
            signIn = selected
        }

        let accessToken = try await KimiOAuthRefreshCoordinator.shared.accessToken(
            signIn: signIn,
            session: session,
            refreshDisabledMessage: migrated != nil && signIn == selected
                ? "Kimi Code moved its live session to ~/.kimi-code. Import ~/.kimi-code in Kimi settings so Limit Counter can resume refreshes."
                : nil
        )
        return KimiAuthorization(accessToken: accessToken, environment: signIn.environment)
    }

    /// The same sign-in in `~/.kimi-code`, for one still selected in the
    /// `~/.kimi` folder Kimi Code 0.26 moved away from.
    private func migratedSignIn(from signIn: KimiCodeSignIn) -> KimiCodeSignIn? {
        guard signIn.configRoot.lastPathComponent == ".kimi" else { return nil }

        return KimiCodeSignIn.locate(
            from: signIn.configRoot
                .deletingLastPathComponent()
                .appendingPathComponent(".kimi-code", isDirectory: true)
        )
    }

    private func resolvedOAuthFileAccess(from credentials: ProviderCredential) -> KimiOAuthFileAccess? {
        if let bookmarkData = credentials.kimiBookmarkData {
            #if os(macOS)
            var isStale = false
            if let resolvedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                return KimiOAuthFileAccess(selectedURL: resolvedURL, scopeURL: resolvedURL)
            }
            #endif
        }

        guard let path = credentials.normalizedCustomEndpoint else {
            return nil
        }
        let fileURL = URL(fileURLWithPath: path)
        return KimiOAuthFileAccess(selectedURL: fileURL, scopeURL: fileURL)
    }

    /// The plan Kimi shows the signed-in account, such as "Pro", or `nil`
    /// when `/me` does not answer.
    private func fetchPlanName(from url: URL, accessToken: String) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        return KimiUsageNormalizer.planName(fromUserInfo: data)
    }

    private func resolvedUsageURL(
        from credentials: ProviderCredential,
        environment: KimiCodeEnvironment?
    ) throws -> URL {
        if !shouldUseOAuthFile(credentials),
           let customEndpoint = credentials.normalizedCustomEndpoint,
           customEndpoint.hasPrefix("http") {
            guard let baseURL = URL(string: customEndpoint) else {
                throw ProviderFetchError.parsingError("Custom Kimi endpoint is not a valid URL.")
            }

            if baseURL.lastPathComponent == "usages" {
                return baseURL
            }
            return baseURL.appendingPathComponent("usages")
        }

        return environment?.usageURL ?? URL(string: "https://api.kimi.com/coding/v1/usages")!
    }
}

private nonisolated struct KimiAuthorization {
    let accessToken: String
    /// The deployment a CLI sign-in belongs to; `nil` for a Console API key.
    let environment: KimiCodeEnvironment?
}

private extension ProviderCredential {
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

private nonisolated struct KimiOAuthFileAccess {
    /// The folder or file the user granted, for `KimiCodeSignIn.locate`.
    let selectedURL: URL
    let scopeURL: URL
}

private nonisolated struct KimiOAuthFile: Decodable {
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

private nonisolated struct KimiOAuthRefreshResponse: Decodable {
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

private nonisolated enum KimiOAuthRefreshFailure: Error {
    case rejected
}

private actor KimiOAuthRefreshCoordinator {
    static let shared = KimiOAuthRefreshCoordinator()

    private static let clientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
    private static let minimumRefreshLeeway: TimeInterval = 5 * 60
    private static let lockWaitTimeout: TimeInterval = 15

    func accessToken(
        signIn: KimiCodeSignIn,
        session: URLSession,
        refreshDisabledMessage: String?
    ) async throws -> String {
        let fileURL = signIn.fileURL
        let initial = try loadOAuthFile(at: fileURL)
        guard !initial.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderFetchError.invalidCredential
        }

        if !shouldRefresh(initial) {
            return initial.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        KimiLog.info(
            "Kimi Code sign-in \(signIn.environment.slot): token expires in "
            + "\(Int(initial.expiresAt - Date().timeIntervalSince1970)) s, renewing"
        )

        if let refreshDisabledMessage {
            throw ProviderFetchError.credentialExpired(refreshDisabledMessage)
        }

        guard let refreshToken = initial.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !refreshToken.isEmpty else {
            throw ProviderFetchError.credentialExpired(
                "Kimi CLI OAuth token is expired and has no refresh token. Run `/login` in Kimi CLI, then import `~/.kimi-code` again."
            )
        }

        let configRoot = signIn.configRoot
        let lockURL = try await acquireRefreshLock(configRoot: configRoot, slot: signIn.environment.slot)
        let heartbeat = heartbeatLock(at: lockURL)
        defer {
            heartbeat.cancel()
            try? FileManager.default.removeItem(at: lockURL)
        }
        KimiLog.info("Kimi Code sign-in: renewal lock taken")
        try verifyCredentialDirectoryIsWritable(fileURL: fileURL)

        // Another Kimi process may have refreshed while this app waited.
        let afterLock = try loadOAuthFile(at: fileURL)
        if !shouldRefresh(afterLock) {
            return afterLock.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let activeRefreshToken = afterLock.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !activeRefreshToken.isEmpty else {
            throw ProviderFetchError.credentialExpired(
                "Kimi CLI OAuth token is expired and has no refresh token. Run `/login` in Kimi CLI, then import `~/.kimi-code` again."
            )
        }

        let refreshed: KimiOAuthRefreshResponse
        do {
            refreshed = try await refresh(
                refreshToken: activeRefreshToken,
                environment: signIn.environment,
                configRoot: configRoot,
                session: session
            )
        } catch KimiOAuthRefreshFailure.rejected {
            // A different Kimi process may have completed rotation despite a
            // stale or ignored lock. Prefer its newly persisted token before
            // asking the user to authenticate again.
            let recovered = try loadOAuthFile(at: fileURL)
            if recovered.refreshToken != activeRefreshToken,
               !shouldRefresh(recovered) {
                return recovered.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            throw ProviderFetchError.credentialExpired(
                "Kimi rejected the saved refresh token. Run `/login` in Kimi CLI, then import `~/.kimi-code` again."
            )
        }
        try persist(refreshed, preserving: afterLock, at: fileURL)
        KimiLog.info("Kimi Code sign-in: renewed and saved the rotated token")
        return refreshed.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shouldRefresh(_ oauthFile: KimiOAuthFile, now: Date = Date()) -> Bool {
        let dynamicLeeway = max(
            Self.minimumRefreshLeeway,
            (oauthFile.expiresIn ?? 0) * 0.5
        )
        return oauthFile.expiresAt - now.timeIntervalSince1970 < dynamicLeeway
    }

    private func loadOAuthFile(at url: URL) throws -> KimiOAuthFile {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            throw ProviderFetchError.credentialExpired(
                "Kimi Code CLI has no sign-in at `credentials/\(url.lastPathComponent)`. Run `/login` in Kimi Code, then import `~/.kimi-code` again in Kimi settings."
            )
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        do {
            return try JSONDecoder().decode(KimiOAuthFile.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to read Kimi CLI OAuth file.")
        }
    }

    /// Takes the lock the CLI's own refresh takes for this slot:
    /// `oauth/<slot>.lock`, a directory kept fresh by `heartbeatLock`.
    private func acquireRefreshLock(configRoot: URL, slot: String) async throws -> URL {
        let fileManager = FileManager.default
        let oauthDirectory = configRoot.appendingPathComponent("oauth", isDirectory: true)
        let lockTarget = oauthDirectory.appendingPathComponent(slot)
        let lockURL = oauthDirectory.appendingPathComponent("\(slot).lock", isDirectory: true)

        do {
            try fileManager.createDirectory(
                at: oauthDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if !fileManager.fileExists(atPath: lockTarget.path) {
                guard fileManager.createFile(
                    atPath: lockTarget.path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        } catch {
            throw ProviderFetchError.credentialExpired(
                "Limit Counter needs read/write access to `~/.kimi-code` to renew Kimi's rotating OAuth token. Import the folder again in Kimi settings."
            )
        }

        let deadline = Date().addingTimeInterval(Self.lockWaitTimeout)
        while true {
            do {
                try fileManager.createDirectory(
                    at: lockURL,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
                return lockURL
            } catch {
                guard fileManager.fileExists(atPath: lockURL.path) else {
                    throw ProviderFetchError.networkError(underlying: error)
                }

                if let modifiedAt = try? lockURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(modifiedAt) > 10 {
                    try? fileManager.removeItem(at: lockURL)
                    continue
                }

                guard Date() < deadline else {
                    if fileManager.fileExists(atPath: lockURL.path) {
                        throw ProviderFetchError.networkError(
                            underlying: CocoaError(.fileLocking)
                        )
                    }
                    continue
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func heartbeatLock(at lockURL: URL) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: lockURL.path
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func verifyCredentialDirectoryIsWritable(fileURL: URL) throws {
        let probeURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".limit-counter-write-probe-\(UUID().uuidString)")
        do {
            try Data().write(to: probeURL, options: .withoutOverwriting)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: probeURL.path
            )
            try FileManager.default.removeItem(at: probeURL)
        } catch {
            try? FileManager.default.removeItem(at: probeURL)
            throw ProviderFetchError.credentialExpired(
                "Limit Counter needs read/write access to `~/.kimi-code` to renew Kimi's rotating OAuth token. Import the folder again in Kimi settings."
            )
        }
    }

    private func refresh(
        refreshToken: String,
        environment: KimiCodeEnvironment,
        configRoot: URL,
        session: URLSession
    ) async throws -> KimiOAuthRefreshResponse {
        // A sign-in only renews with the deployment that issued it.
        guard let tokenURL = environment.tokenURL else {
            throw ProviderFetchError.parsingError("Kimi Code's OAuth host is not a valid URL.")
        }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        addDeviceHeaders(to: &request, configRoot: configRoot)

        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken)
        ]
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }

        let oauthErrorCode = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        KimiLog.info(
            "Kimi Code OAuth renewal \(tokenURL.host ?? "?"): HTTP \(httpResponse.statusCode)"
            + (oauthErrorCode.map { ", error \($0)" } ?? "")
        )
        if httpResponse.statusCode == 401
            || httpResponse.statusCode == 403
            || oauthErrorCode == "invalid_grant" {
            throw KimiOAuthRefreshFailure.rejected
        }

        switch httpResponse.statusCode {
        case 200..<300:
            do {
                let refreshed = try JSONDecoder().decode(KimiOAuthRefreshResponse.self, from: data)
                guard !refreshed.accessToken.isEmpty,
                      !refreshed.refreshToken.isEmpty,
                      refreshed.expiresIn > 0 else {
                    throw ProviderFetchError.parsingError("Kimi OAuth refresh returned incomplete credentials.")
                }
                return refreshed
            } catch let error as ProviderFetchError {
                throw error
            } catch {
                throw ProviderFetchError.parsingError("Unable to parse Kimi OAuth refresh response.")
            }
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            throw ProviderFetchError.parsingError(
                "Kimi OAuth refresh returned HTTP \(httpResponse.statusCode)."
            )
        }
    }

    private func addDeviceHeaders(to request: inout URLRequest, configRoot: URL) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "1.0"
        let deviceIDURL = configRoot.appendingPathComponent("device_id")
        let deviceID = (try? String(contentsOf: deviceIDURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        request.setValue("kimi_code_cli", forHTTPHeaderField: "X-Msh-Platform")
        request.setValue(asciiHeader(version), forHTTPHeaderField: "X-Msh-Version")
        request.setValue(asciiHeader(ProcessInfo.processInfo.hostName), forHTTPHeaderField: "X-Msh-Device-Name")
        #if os(macOS)
        let platformName = "macOS"
        #else
        let platformName = "iOS"
        #endif
        request.setValue(asciiHeader("\(platformName) \(ProcessInfo.processInfo.operatingSystemVersionString)"), forHTTPHeaderField: "X-Msh-Device-Model")
        request.setValue(asciiHeader(ProcessInfo.processInfo.operatingSystemVersionString), forHTTPHeaderField: "X-Msh-Os-Version")
        if let deviceID, !deviceID.isEmpty {
            request.setValue(asciiHeader(deviceID), forHTTPHeaderField: "X-Msh-Device-Id")
        }
    }

    private func asciiHeader(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7e }
        let sanitized = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? "unknown" : sanitized
    }

    private func persist(
        _ refreshed: KimiOAuthRefreshResponse,
        preserving previous: KimiOAuthFile,
        at fileURL: URL,
        now: Date = Date()
    ) throws {
        let data: Data
        do {
            let currentData = try Data(contentsOf: fileURL)
            guard var json = try JSONSerialization.jsonObject(with: currentData) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            json["access_token"] = refreshed.accessToken
            json["refresh_token"] = refreshed.refreshToken
            json["expires_at"] = floor(now.timeIntervalSince1970 + refreshed.expiresIn)
            json["expires_in"] = refreshed.expiresIn
            json["scope"] = refreshed.scope ?? previous.scope ?? "kimi-code"
            json["token_type"] = refreshed.tokenType ?? previous.tokenType ?? "Bearer"
            data = try JSONSerialization.data(
                withJSONObject: json,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        } catch {
            throw ProviderFetchError.parsingError("Unable to update Kimi CLI OAuth credentials.")
        }

        do {
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            throw ProviderFetchError.credentialExpired(
                "Limit Counter needs read/write access to `~/.kimi-code` to save Kimi's rotated OAuth token. Import the folder again in Kimi settings."
            )
        }
    }
}

/// Reads Kimi CLI's local transcript files (`wire.jsonl`) and emits one
/// `UsageEvent` per assistant turn so the activity heatmap can render Kimi
/// activity alongside the API-fetched quota meters. Best-effort: returns []
/// when the sandbox denies access to the transcripts root.
enum KimiLocalTranscriptReader {
    /// Heatmap window — only files modified within this lookback are scanned.
    private static let lookback: TimeInterval = 30 * 24 * 60 * 60
    /// Cap to keep parse time bounded on heavy users.
    private static let maxFiles = 80
    private static let maxEventsPerFile = 500
    /// Heatmap rows are 2-hour wide, matching `ClaudeHeatmapEventBucketer`.
    /// Aggregating per-turn events into per-bucket totals (a) avoids
    /// crowding 50+ messages into one cell with no visible benefit and
    /// (b) gives us a stable cross-fetch content fingerprint via the
    /// bucket's wall-clock start time. Same shape Claude uses.
    private static let bucketHours = 2
    private static let parseCacheProvider = "kimiWire"

    /// One `StatusUpdate`: when the turn completed and the tokens it reported
    /// (nil when it reported none).
    private struct Turn: Codable {
        let timestamp: TimeInterval
        let tokens: Double?

        enum CodingKeys: String, CodingKey {
            case timestamp = "t"
            case tokens = "k"
        }
    }

    /// Returns recent `UsageEvent`s found under `kimiRootURL/sessions/**/wire.jsonl`,
    /// aggregated into 2-hour heatmap buckets for visual consistency with Claude.
    /// Caller is responsible for any security-scoped access bracketing.
    static func loadEvents(kimiRootURL: URL, parseCache: TelemetryParseCache = .shared) -> [UsageEvent] {
        let sessionsRoot = kimiRootURL.lastPathComponent == "sessions"
            ? kimiRootURL
            : kimiRootURL.appendingPathComponent("sessions")

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sessionsRoot.path) else {
            print("[KimiProvider] Local scan: sessions root not found at \(sessionsRoot.path)")
            return []
        }

        let cutoff = Date().addingTimeInterval(-lookback)
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let enumerator = fileManager.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            print("[KimiProvider] Local scan: enumeration failed for \(sessionsRoot.path) (sandbox/permission?)")
            return []
        }

        var wireFiles: [(url: URL, modified: Date, size: Int)] = []
        for case let url as URL in enumerator where url.lastPathComponent == "wire.jsonl" {
            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true else { continue }
            let mtime = values.contentModificationDate ?? .distantPast
            guard mtime >= cutoff else { continue }
            wireFiles.append((url, mtime, values.fileSize ?? 0))
        }
        wireFiles.sort { $0.modified > $1.modified }
        let scanList = wireFiles.prefix(maxFiles)

        if wireFiles.isEmpty {
            print("[KimiProvider] Local scan: 0 wire.jsonl files under \(sessionsRoot.path) within 30-day window")
            return []
        }

        // Only the session being written to changes between refreshes; the
        // rest are served from the cache instead of being re-read whole.
        parseCache.prune(provider: parseCacheProvider, keepingNewest: maxFiles * 3)
        defer { parseCache.persist() }

        var turns: [Turn] = []
        for file in scanList {
            if let cached = parseCache.value(
                [Turn].self,
                provider: parseCacheProvider,
                path: file.url.path,
                modifiedAt: file.modified,
                size: file.size
            ) {
                turns.append(contentsOf: cached)
                continue
            }
            guard let parsed = parseWireJSONL(at: file.url) else { continue }
            parseCache.store(
                parsed,
                provider: parseCacheProvider,
                path: file.url.path,
                modifiedAt: file.modified,
                size: file.size
            )
            turns.append(contentsOf: parsed)
        }

        let bucketed = bucketEvents(turns)

        if let oldest = bucketed.map(\.timestamp).min(),
           let newest = bucketed.map(\.timestamp).max() {
            print("[KimiProvider] Local scan: \(scanList.count) file(s), \(turns.count) turns -> \(bucketed.count) heatmap buckets (oldest=\(oldest) newest=\(newest))")
        } else {
            print("[KimiProvider] Local scan: \(scanList.count) file(s) scanned but produced 0 heatmap buckets (no parseable StatusUpdate lines)")
        }

        return bucketed
    }

    /// Collapses per-turn records into 2-hour `.bucket` events
    /// keyed by local-time bucket start. Sums token counts within each
    /// bucket. Mirrors `ClaudeHeatmapEventBucketer`. The model field
    /// stays "Kimi" so `guessProviderFromModel` resolves correctly when
    /// the heatmap renders.
    private static func bucketEvents(_ turns: [Turn]) -> [UsageEvent] {
        guard !turns.isEmpty else { return [] }
        let calendar = Calendar.current
        var totals: [Date: Double] = [:]

        for turn in turns {
            let bucketStart = bucketStart(for: Date(timeIntervalSince1970: turn.timestamp), calendar: calendar)
            totals[bucketStart, default: 0] += turn.tokens ?? 0
        }

        return totals
            .compactMap { bucketStart, tokens -> UsageEvent? in
                guard tokens > 0 else {
                    // Zero-token bucket: still surface as an activity
                    // marker so the heatmap shows Kimi was used in that
                    // window, even when token counts weren't reported.
                    return UsageEvent(
                        timestamp: bucketStart,
                        tokens: nil,
                        model: "Kimi",
                        type: .bucket
                    )
                }
                return UsageEvent(
                    timestamp: bucketStart,
                    tokens: tokens,
                    model: "Kimi",
                    type: .bucket
                )
            }
            .sorted { $0.timestamp > $1.timestamp }
    }

    private static func bucketStart(for date: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        let bucketIndex = max(0, min(11, hour / bucketHours))
        return calendar.date(byAdding: .hour, value: bucketIndex * bucketHours, to: dayStart)
            ?? dayStart.addingTimeInterval(Double(bucketIndex * bucketHours * 3600))
    }

    /// Parses one `wire.jsonl` file. Emits a single turn per
    /// `StatusUpdate` line — that's the message Kimi CLI writes once per
    /// completed turn, and it contains the authoritative token counts.
    /// Nil when the file cannot be read, which is retried next scan.
    private static func parseWireJSONL(at url: URL) -> [Turn]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        // A file that is not UTF-8 throughout has always yielded nothing.
        guard String(data: data, encoding: .utf8) != nil else { return [] }

        var turns: [Turn] = []
        turns.reserveCapacity(64)

        for rawLine in lines(in: data) {
            if turns.count >= maxEventsPerFile { break }
            guard let json = jsonObject(inLine: rawLine) else { continue }

            guard let tsValue = json["timestamp"],
                  let timestampSec = numericValue(tsValue) else { continue }

            guard let message = json["message"] as? [String: Any],
                  let type = message["type"] as? String,
                  type == "StatusUpdate",
                  let payload = message["payload"] as? [String: Any] else {
                continue
            }

            let tokenUsage = payload["token_usage"] as? [String: Any]
            let inputOther     = numericValue(tokenUsage?["input_other"]) ?? 0
            let output         = numericValue(tokenUsage?["output"]) ?? 0
            let cacheRead      = numericValue(tokenUsage?["input_cache_read"]) ?? 0
            let cacheCreation  = numericValue(tokenUsage?["input_cache_creation"]) ?? 0
            let totalTokens    = inputOther + output + cacheRead + cacheCreation

            turns.append(Turn(timestamp: timestampSec, tokens: totalTokens > 0 ? totalTokens : nil))
        }
        return turns
    }

    /// The file's non-empty lines, split where `String.split(separator: "\n")`
    /// splits its text: at each LF, except one that ends a CR LF pair, which
    /// is a single Character. Scanning bytes avoids walking the file
    /// Character by Character.
    static func lines(in data: Data) -> [Data] {
        var lines: [Data] = []
        data.withUnsafeBytes { bytes in
            var lineStart = 0
            for index in 0..<bytes.count where bytes[index] == 0x0A {
                guard index == 0 || bytes[index - 1] != 0x0D else { continue }
                if index > lineStart {
                    lines.append(data[(data.startIndex + lineStart)..<(data.startIndex + index)])
                }
                lineStart = index + 1
            }
            if bytes.count > lineStart {
                lines.append(data[(data.startIndex + lineStart)..<data.endIndex])
            }
        }
        return lines
    }

    /// Parses a line's raw bytes; a line the parser rejects as it stands takes
    /// the trimmed-String path, which decides exactly as it always has.
    private static func jsonObject(inLine line: Data) -> [String: Any]? {
        if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            return json
        }
        let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let v = value as? Double { return v }
        if let v = value as? Int { return Double(v) }
        if let v = value as? NSNumber { return v.doubleValue }
        if let v = value as? String { return Double(v) }
        return nil
    }
}

enum KimiUsageNormalizer {
    /// `planName`, from `/me`, wins over any plan the payload names.
    static func snapshot(
        from data: Data,
        fetchedAt: Date = Date(),
        planName: String? = nil
    ) throws -> QuotaSnapshot {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Kimi usage response was not a JSON object.")
        }
        return try snapshot(from: payload, fetchedAt: fetchedAt, planName: planName)
    }

    static func snapshot(
        from payload: [String: Any],
        fetchedAt: Date = Date(),
        planName: String? = nil
    ) throws -> QuotaSnapshot {
        // `usages` holds exactly the windows the plan has: Pro and the entry
        // plan get 5h and monthly, Allegretto and Vivace add weekly. The
        // older `limits`/`usage` fields still arrive beside it, but Kimi
        // Code's own `/usage` no longer reads them, so they stand in for a
        // payload without `usages`, and otherwise only correct a `usages`
        // ratio they show to be stale (see `reconcilingStaleRatios`).
        var windows = planWindows(from: payload["usages"])
        if windows.isEmpty {
            windows = legacyWindows(from: payload)
        } else {
            windows = reconcilingStaleRatios(windows, with: payload)
        }

        guard !windows.isEmpty else {
            throw ProviderFetchError.parsingError("Kimi usage response did not contain quota windows.")
        }

        var stats: [QuotaStat] = []
        if let parallel = payload["parallel"] as? [String: Any],
           let parallelLimit = number(parallel["limit"]) {
            stats.append(
                QuotaStat(
                    label: "Parallel Limit",
                    value: parallelLimit,
                    unit: "tasks",
                    subtitle: "Concurrent Kimi Code requests"
                )
            )
        }

        var balances: [QuotaBalance] = []
        if let totalQuota = payload["totalQuota"] as? [String: Any],
           let remaining = number(totalQuota["remaining"]) {
            let limit = number(totalQuota["limit"])
            balances.append(
                QuotaBalance(
                    label: "Total Quota",
                    amount: remaining,
                    unit: "quota",
                    subtitle: limit.map { "\($0.compactString) total membership quota" },
                    resetDate: nil
                )
            )
        }

        return QuotaSnapshot(
            providerID: .kimi,
            displayName: "Kimi Code",
            planName: planName ?? self.planName(from: payload),
            windows: windows,
            stats: stats,
            balances: balances,
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }

    /// The plan name in a `/me` response, such as "Pro".
    static func planName(fromUserInfo data: Data) -> String? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return string(payload["user_level_name"])
    }

    /// The windows in `usages`, in the order Kimi Code lists them. Each entry
    /// is `{ used_ratio, reset_time }`; one the plan lacks is left out.
    private static func planWindows(from value: Any?) -> [QuotaWindow] {
        guard let usages = value as? [String: Any] else { return [] }

        var windows: [QuotaWindow] = []
        if let entry = usageEntry(usages["limit_5h"]) {
            windows.append(percentWindow(
                label: "5H",
                kind: .sliding,
                entry: entry,
                subtitle: "Rolling 5h quota"
            ))
        }
        if let entry = usageEntry(usages["limit_7d"]) {
            windows.append(percentWindow(
                label: "Weekly",
                kind: .weekly,
                entry: entry,
                subtitle: "Kimi Code membership quota"
            ))
        }
        if let entry = usageEntry(usages["limit_month_total"]) {
            windows.append(percentWindow(
                label: "Monthly",
                kind: .monthly,
                entry: entry,
                subtitle: monthlySubtitle(
                    totalRatio: entry.usedRatio,
                    codeRatio: usageEntry(usages["limit_month_code"])?.usedRatio
                )
            ))
        }
        return windows
    }

    private static func usageEntry(_ value: Any?) -> (usedRatio: Double, resetDate: Date?)? {
        guard let entry = value as? [String: Any],
              let usedRatio = number(entry["used_ratio"]),
              usedRatio.isFinite else {
            return nil
        }
        return (usedRatio, date(entry["reset_time"]))
    }

    private static func percentWindow(
        label: String,
        kind: QuotaWindowKind,
        entry: (usedRatio: Double, resetDate: Date?),
        subtitle: String
    ) -> QuotaWindow {
        QuotaWindow(
            label: label,
            windowKind: kind,
            used: clampedRatio(entry.usedRatio) * 100,
            total: 100,
            resetDate: entry.resetDate,
            unit: "%",
            subtitle: subtitle
        )
    }

    /// The monthly quota is shared with the Kimi app, so the window says how
    /// it splits, rounded as Kimi Code's `/usage` rounds it.
    private static func monthlySubtitle(totalRatio: Double, codeRatio: Double?) -> String {
        guard let codeRatio else { return "Shared Kimi membership quota" }
        let code = clampedRatio(codeRatio)
        let app = clampedRatio(((totalRatio - code) * 1_000_000).rounded() / 1_000_000)
        return "Kimi Code \(Int((code * 100).rounded()))% · Kimi app \(Int((app * 100).rounded()))%"
    }

    private static func clampedRatio(_ ratio: Double) -> Double {
        min(max(ratio, 0), 1)
    }

    /// `usages` can report a stale `used_ratio` of 0 for a window the account
    /// has already exhausted, while the `limits` entry beside it (same window,
    /// same reset time) says `used == limit` and Kimi answers 403. Where a
    /// plan window has a legacy twin, the more-exhausted of the two is shown:
    /// the 300-minute `limits` entry for 5H, and `usage` for Weekly. A plan
    /// without a weekly window does not gain one from `usage`.
    private static func reconcilingStaleRatios(
        _ windows: [QuotaWindow],
        with payload: [String: Any]
    ) -> [QuotaWindow] {
        let legacyFiveHour = KimiLimitsParser.fiveHour(inLimits: payload["limits"])
        let legacyWeekly = (payload["usage"] as? [String: Any]).flatMap(KimiLimitsParser.percent(fromDetail:))
        return windows.map { window in
            let legacy: (percent: Double, resetDate: Date?)?
            switch window.windowKind {
            case .sliding: legacy = legacyFiveHour
            case .weekly: legacy = legacyWeekly
            default: legacy = nil
            }
            guard let legacy, legacy.percent > window.used else { return window }
            return QuotaWindow(
                label: window.label,
                windowKind: window.windowKind,
                used: legacy.percent,
                total: window.total,
                resetDate: window.resetDate ?? legacy.resetDate,
                unit: window.unit,
                subtitle: window.subtitle
            )
        }
    }

    /// Windows from the payload Kimi Code sent before `usages`: rolling
    /// `limits` in quota units, and `usage` as the weekly quota.
    private static func legacyWindows(from payload: [String: Any]) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []

        if let limits = payload["limits"] as? [[String: Any]] {
            for limit in limits {
                let detail = (limit["detail"] as? [String: Any]) ?? limit
                let window = limit["window"] as? [String: Any]
                let label = labelForLimitWindow(window)
                let subtitle = subtitleForLimitWindow(window)
                if let quotaWindow = quotaWindow(
                    label: label,
                    kind: .sliding,
                    detail: detail,
                    subtitle: subtitle
                ) {
                    windows.append(quotaWindow)
                }
            }
        }

        if let usage = payload["usage"] as? [String: Any],
           let weeklyWindow = quotaWindow(
                label: "Weekly",
                kind: .weekly,
                detail: usage,
                subtitle: "Kimi Code membership quota"
           ) {
            windows.append(weeklyWindow)
        }

        return windows
    }

    private static func quotaWindow(
        label: String,
        kind: QuotaWindowKind,
        detail: [String: Any],
        subtitle: String?
    ) -> QuotaWindow? {
        let limit = number(detail["limit"])
        let remaining = number(detail["remaining"])
        let explicitUsed = number(detail["used"])
        let resetDate = date(detail["resetTime"] ?? detail["reset_time"] ?? detail["resetAt"] ?? detail["reset_at"])

        guard limit != nil || remaining != nil || explicitUsed != nil else {
            return nil
        }

        let used: Double
        if let explicitUsed {
            if let limit {
                used = min(max(explicitUsed, 0), limit)
            } else {
                used = max(explicitUsed, 0)
            }
        } else if let limit, let remaining {
            used = min(max(limit - remaining, 0), limit)
        } else {
            used = 0
        }

        return QuotaWindow(
            label: label,
            windowKind: kind,
            used: used,
            total: limit,
            resetDate: resetDate,
            unit: "quota",
            subtitle: subtitle
        )
    }

    private static func labelForLimitWindow(_ window: [String: Any]?) -> String {
        guard let duration = number(window?["duration"]),
              let unit = string(window?["timeUnit"] ?? window?["time_unit"]) else {
            return "Rolling"
        }

        return durationLabel(duration: duration, timeUnit: unit) ?? "Rolling"
    }

    private static func subtitleForLimitWindow(_ window: [String: Any]?) -> String {
        guard let duration = number(window?["duration"]),
              let unit = string(window?["timeUnit"] ?? window?["time_unit"]),
              let label = durationLabel(duration: duration, timeUnit: unit)?.lowercased() else {
            return "Rolling quota window"
        }

        return "Rolling \(label) quota"
    }

    private static func durationLabel(duration: Double, timeUnit: String) -> String? {
        let unit = timeUnit.uppercased()
        let rounded = Int(duration.rounded())

        if unit.contains("MINUTE") {
            if rounded % 60 == 0 {
                return "\(rounded / 60)H"
            }
            return "\(rounded)M"
        }

        if unit.contains("HOUR") {
            return "\(rounded)H"
        }

        if unit.contains("DAY") {
            return "\(rounded)D"
        }

        return nil
    }

    private static func planName(from payload: [String: Any]) -> String? {
        let user = payload["user"] as? [String: Any]
        let membership = user?["membership"] as? [String: Any]
        if let level = string(membership?["level"]) {
            return membershipName(for: level)
        }
        if let subType = string(payload["subType"]) {
            return prettyRawName(subType, droppingPrefix: "TYPE_")
        }
        return nil
    }

    private static func membershipName(for rawLevel: String) -> String {
        switch rawLevel.uppercased() {
        case "LEVEL_FREE":
            return "Adagio"
        case "LEVEL_BEGINNER", "BEGINNER",
             "LEVEL_BASIC", "BASIC",
             "LEVEL_MODERATO", "MODERATO":
            return "Moderato"
        case "LEVEL_INTERMEDIATE", "INTERMEDIATE",
             "LEVEL_PRO", "PRO",
             "LEVEL_ALLEGRETTO", "ALLEGRETTO":
            return "Allegretto"
        case "LEVEL_ADVANCED", "ADVANCED",
             "LEVEL_MAX", "MAX",
             "LEVEL_ALLEGRO", "ALLEGRO":
            return "Allegro"
        case "LEVEL_ULTRA", "ULTRA",
             "LEVEL_VIVACE", "VIVACE",
             "LEVEL_STANDARD", "STANDARD":
            return "Vivace"
        default:
            return prettyRawName(rawLevel, droppingPrefix: "LEVEL_")
        }
    }

    private static func prettyRawName(_ raw: String, droppingPrefix prefix: String) -> String {
        let trimmed = raw.uppercased().hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
        return trimmed
            .split(separator: "_")
            .map { part in
                let lower = part.lowercased()
                return lower.prefix(1).uppercased() + lower.dropFirst()
            }
            .joined(separator: " ")
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let value = value as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return String(describing: value)
    }

    private static func date(_ value: Any?) -> Date? {
        KimiLimitsParser.date(string(value))
    }
}

/// The `{ window: { duration, timeUnit }, detail: { limit, used, remaining,
/// resetTime } }` entries Kimi Code's `/usages` sends in `limits`, and the
/// kimi.ai billing gateway's `GetUsages` sends per scope. Read without an
/// actor, so the web session's parser can share it.
nonisolated enum KimiLimitsParser {
    /// The used share of the 300-minute entry in a `limits` array.
    static func fiveHour(inLimits value: Any?) -> (percent: Double, resetDate: Date?)? {
        guard let limits = value as? [[String: Any]] else { return nil }
        for limit in limits {
            guard let window = limit["window"] as? [String: Any],
                  minutes(window) == 300,
                  let reading = percent(fromDetail: (limit["detail"] as? [String: Any]) ?? limit) else {
                continue
            }
            return reading
        }
        return nil
    }

    /// `used` (or `limit - remaining`) over `limit`, as a percent in 0...100.
    static func percent(fromDetail detail: [String: Any]) -> (percent: Double, resetDate: Date?)? {
        guard let limit = number(detail["limit"]), limit > 0 else { return nil }
        let used: Double
        if let explicitUsed = number(detail["used"]) {
            used = explicitUsed
        } else if let remaining = number(detail["remaining"]) {
            used = limit - remaining
        } else {
            return nil
        }
        let resetValue = detail["resetTime"] ?? detail["reset_time"] ?? detail["resetAt"] ?? detail["reset_at"]
        return (min(max(used / limit, 0), 1) * 100, date(resetValue as? String))
    }

    /// ISO 8601, with Kimi's nanosecond fractions cut to the six digits
    /// `ISO8601DateFormatter` accepts.
    static func date(_ text: String?) -> Date? {
        guard var value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }

        let fractionalPattern = #"(\.\d{6})\d+(Z|[+-]\d{2}:\d{2})$"#
        if let regex = try? NSRegularExpression(pattern: fractionalPattern),
           let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
           match.numberOfRanges == 3,
           let fractionRange = Range(match.range(at: 1), in: value),
           let suffixRange = Range(match.range(at: 2), in: value) {
            value = String(value[..<fractionRange.lowerBound])
                + String(value[fractionRange])
                + String(value[suffixRange])
        }

        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: value) {
            return date
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    private static func minutes(_ window: [String: Any]) -> Double? {
        guard let duration = number(window["duration"]),
              let unit = (window["timeUnit"] ?? window["time_unit"]) as? String else {
            return nil
        }
        let upper = unit.uppercased()
        if upper.contains("MINUTE") { return duration }
        if upper.contains("HOUR") { return duration * 60 }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}

// Legacy CodexImportService kept for backward compatibility
public enum CodexImportService {
    public typealias ImportError = CredentialImportService.ImportError
}

