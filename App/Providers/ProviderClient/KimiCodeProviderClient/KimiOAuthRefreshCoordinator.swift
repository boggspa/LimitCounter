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
// MARK: - KimiOAuthRefreshCoordinator

actor KimiOAuthRefreshCoordinator {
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
