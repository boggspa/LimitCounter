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




