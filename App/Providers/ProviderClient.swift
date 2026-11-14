import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - ISO 8601 Timestamps

/// Internet-format ISO 8601 timestamps, with or without fractional seconds.
///
/// A bare `ISO8601DateFormatter()` rejects fractional seconds, and so did
/// `JSONDecoder`'s `.iso8601` strategy before Foundation's ISO 8601 parsing
/// became lenient in Swift 6.2. Most sources this app reads write them:
/// Gemini CLI stamps every session line with JavaScript's `toISOString()`
/// (`2026-05-01T10:00:00.000Z`), and protobuf `Timestamp` JSON carries
/// fractional digits whenever its nanos are non-zero. Whole seconds are
/// tried first, then fractional, so both forms parse on every Foundation.
nonisolated enum ISO8601Timestamp {
    // Both formatters are configured once and never mutated afterwards, the
    // same way `ClaudeCodeLocalStateReader` and `CodexTelemetryReader` share
    // theirs, so per-line decoding of large session histories stays cheap.
    nonisolated(unsafe) private static let wholeSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    nonisolated(unsafe) private static let fractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// `2026-05-01T10:00:00Z` or `2026-05-01T10:00:00.000Z`; nil otherwise.
    static func date(from text: String) -> Date? {
        wholeSeconds.date(from: text) ?? fractionalSeconds.date(from: text)
    }

    /// Drop-in replacement for `JSONDecoder.DateDecodingStrategy.iso8601`
    /// that also accepts fractional seconds.
    static var decodingStrategy: JSONDecoder.DateDecodingStrategy {
        .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = Self.date(from: text) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Unparseable date: \(text)"
                )
            }
            return date
        }
    }
}

// MARK: - TaskWraith Unified Telemetry Source

/// Reads TaskWraith's unified usage telemetry (`usage.json`) and emits
/// per-provider `UsageEvent` records.
///
/// TaskWraith maintains a JSON array at
/// `~/Library/Application Support/taskwraith/usage.json` that records every
/// chat/run across providers — Kimi, Gemini, Codex, Claude — in a clean
/// structured form. This is a richer signal than per-provider local
/// scanners for users who drive activity through TaskWraith, since one
/// file aggregates everything.
enum AGBenchUsageReader {
    private static let usageFileRelativePath = "usage.json"
    private static let maximumUsageFileBytes = 32 * 1_024 * 1_024

    /// A `usage.json` record with a provider and a timestamp; records without
    /// either are never events for any provider.
    private struct Row {
        let provider: String
        let timestamp: Date
        let totalTokens: Double?
        let model: String?
    }

    /// The last parsed version of `usage.json`. TaskWraith rewrites the file
    /// only when a run finishes, yet Claude, Codex and Kimi each re-parsed
    /// all of it on every refresh.
    private static let parsedRowsLock = NSLock()
    private static var parsedRows: (path: String, modifiedAt: Date, size: Int, rows: [Row])?

    /// Returns recent `UsageEvent`s drawn from `usage.json` for the
    /// given provider key. Provider keys match TaskWraith's internal naming
    /// (`"kimi"`, `"gemini"`, `"codex"`, `"claude"`), not our
    /// `ProviderID.rawValue`.
    ///
    /// Returns `[]` on any failure (file missing, JSON malformed,
    /// sandbox denial). Failures log to console so they surface without
    /// breaking the calling provider's fetch.
    static func events(
        forProviderKey providerKey: String,
        rootURL: URL,
        retentionDays: Int = 35,
        now: Date = Date()
    ) -> [UsageEvent] {
        let fileURL = resolveUsageFileURL(rootURL: rootURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            print("[AGBenchReader] usage.json not found at \(fileURL.path)")
            return []
        }

        guard let values = try? fileURL.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
              ),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize >= 0,
              fileSize <= maximumUsageFileBytes else {
            print("[AGBenchReader] Read failed for \(fileURL.path) (sandbox / permissions?)")
            return []
        }

        let rows: [Row]
        switch parsedRows(of: fileURL, modifiedAt: values.contentModificationDate, size: fileSize) {
        case .unreadable:
            print("[AGBenchReader] Read failed for \(fileURL.path) (sandbox / permissions?)")
            return []
        case .unexpectedShape:
            print("[AGBenchReader] usage.json had unexpected shape (not a top-level array)")
            return []
        case .rows(let parsed):
            rows = parsed
        }

        let horizon = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        let normalizedKey = providerKey.lowercased()
        var events: [UsageEvent] = []
        events.reserveCapacity(rows.count)

        for row in rows where row.provider == normalizedKey && row.timestamp >= horizon {
            let totalTokens = row.totalTokens ?? 0
            // Some records carry tokens == 0 (e.g. a run that failed
            // before producing output); we still emit the event with
            // tokens=nil so it shows up on the heatmap as an activity
            // marker without inflating token totals.
            let tokens: Double? = totalTokens > 0 ? totalTokens : nil
            let model = row.model ?? providerKey

            events.append(
                UsageEvent(
                    timestamp: row.timestamp,
                    tokens: tokens,
                    model: model,
                    type: .message
                )
            )
        }

        print("[AGBenchReader] Loaded \(events.count) events for provider '\(providerKey)' from \(fileURL.lastPathComponent)")
        return events
    }

    private enum ParsedRows {
        case unreadable
        case unexpectedShape
        case rows([Row])
    }

    /// The file's rows, parsed only when it has changed since the last call.
    private static func parsedRows(of fileURL: URL, modifiedAt: Date?, size: Int) -> ParsedRows {
        parsedRowsLock.lock()
        let memo = parsedRows
        parsedRowsLock.unlock()
        if let memo, let modifiedAt,
           memo.path == fileURL.path, memo.modifiedAt == modifiedAt, memo.size == size {
            return .rows(memo.rows)
        }

        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return .unreadable }
        guard let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return .unexpectedShape
        }
        var rows: [Row] = []
        rows.reserveCapacity(records.count)
        for record in records {
            guard let provider = (record["provider"] as? String)?.lowercased(),
                  // Timestamps are Unix epoch milliseconds.
                  let timestampMs = numericValue(record["timestamp"]) else { continue }
            rows.append(
                Row(
                    provider: provider,
                    timestamp: Date(timeIntervalSince1970: timestampMs / 1000),
                    totalTokens: numericValue(record["totalTokens"]),
                    model: record["model"] as? String
                )
            )
        }

        if let modifiedAt {
            parsedRowsLock.lock()
            parsedRows = (fileURL.path, modifiedAt, size, rows)
            parsedRowsLock.unlock()
        }
        return .rows(rows)
    }

    /// Resolves the user-bookmarked root URL into the actual
    /// `usage.json` path. Accepts either:
    ///   - A bookmark on the TaskWraith app-support directory (we append
    ///     `usage.json`).
    ///   - A bookmark directly on `usage.json`.
    private static func resolveUsageFileURL(rootURL: URL) -> URL {
        if rootURL.lastPathComponent == usageFileRelativePath {
            return rootURL
        }
        return rootURL.appendingPathComponent(usageFileRelativePath)
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let v = value as? Double { return v }
        if let v = value as? Int { return Double(v) }
        if let v = value as? NSNumber { return v.doubleValue }
        if let v = value as? String { return Double(v) }
        return nil
    }

    /// Convenience wrapper: resolves the bookmark, opens scoped access,
    /// parses events, tears scoped access down. Most callers should
    /// use this rather than stitching the pieces together.
    static func loadEvents(forProviderKey providerKey: String) -> [UsageEvent] {
        guard let scoped = AGBenchBookmarkStore.startAccess() else {
            return []
        }
        defer { scoped.stop() }
        return events(forProviderKey: providerKey, rootURL: scoped.url)
    }
}

/// Persists a single user-granted security-scoped bookmark to the
/// TaskWraith data directory. Stored in `UserDefaults` under the legacy fixed
/// key so existing grants continue to work
/// rather than the per-provider `ProviderCredential` keychain because
/// the same bookmark is consumed by multiple providers (Kimi, Codex,
/// Gemini, Claude).
enum AGBenchBookmarkStore {
    private static let defaultsKey = "agbenchBookmarkData"

    static var hasBookmark: Bool {
        UserDefaults.standard.data(forKey: defaultsKey) != nil
    }

    static var suggestedDataDirectory: URL {
        #if os(macOS)
        let applicationSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let taskWraith = applicationSupport.appendingPathComponent("taskwraith", isDirectory: true)
        if FileManager.default.fileExists(atPath: taskWraith.path) {
            return taskWraith
        }
        return applicationSupport.appendingPathComponent("agbench", isDirectory: true)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
    }

    @discardableResult
    static func save(url: URL) -> Bool {
        #if os(macOS)
        do {
            let bookmark = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: defaultsKey)
            print("[AGBenchBookmark] Saved bookmark for \(url.path)")
            return true
        } catch {
            print("[AGBenchBookmark] Failed to create bookmark for \(url.path): \(error)")
            return false
        }
        #else
        return false
        #endif
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    /// Resolves the saved bookmark and starts security-scoped access.
    /// Returns the URL plus a closure to release access (caller MUST
    /// invoke). Returns `nil` if no bookmark or unresolvable.
    static func startAccess() -> (url: URL, stop: () -> Void)? {
        guard let bookmark = UserDefaults.standard.data(forKey: defaultsKey) else {
            return nil
        }

        #if os(macOS)
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        ) else {
            print("[AGBenchBookmark] Failed to resolve bookmark — user may need to re-grant access")
            return nil
        }

        if isStale {
            print("[AGBenchBookmark] Bookmark is stale (path moved?) — events may still load but a re-grant is recommended")
        }

        let didStart = url.startAccessingSecurityScopedResource()
        return (url, {
            if didStart { url.stopAccessingSecurityScopedResource() }
        })
        #else
        return nil
        #endif
    }
}

// MARK: - Grok Provider

/// Mirrors TaskWraith's `GrokUsageSnapshot` bridge shape.
///
/// The bridge originally reported the older SuperGrok subscription-credit
/// meter (`creditsUsedPercent`). Grok's `/usage` screen now reports a weekly
/// quota, so the decoder accepts both the new weekly fields and the legacy
/// credit fields until every installed TaskWraith build has moved over.
struct GrokUsageSnapshot: Decodable {
    let usageKind: String?
    let weeklyLimitUsedPercent: Double?
    let weeklyUsedPercent: Double?
    let limitUsedPercent: Double?
    let usedPercent: Double?
    let weeklyLimitUsedDisplay: String?
    let weeklyUsedDisplay: String?
    let weeklyLimitLeftPercent: Double?
    let weeklyLeftPercent: Double?
    let limitLeftPercent: Double?
    let remainingPercent: Double?
    let weeklyLimitLeftDisplay: String?
    let weeklyLeftDisplay: String?
    let creditsUsedPercent: Double?
    let creditsUsedDisplay: String?
    var prepaidBalanceUSD: Double?
    let resetAtText: String?
    let weeklyResetAtText: String?
    let nextResetText: String?
    let resetAt: String?
    let weeklyResetAt: String?
    let nextResetAt: String?
    let periodStartAt: String?
    let periodEndAt: String?
    let limitWindowSeconds: Double?
    let planLabel: String?
    let payAsYouGoEnabled: Bool?
    let refreshedAt: String?
    let confidence: String?

    init(
        usageKind: String?,
        weeklyLimitUsedPercent: Double? = nil,
        weeklyUsedPercent: Double? = nil,
        limitUsedPercent: Double? = nil,
        usedPercent: Double? = nil,
        weeklyLimitUsedDisplay: String? = nil,
        weeklyUsedDisplay: String? = nil,
        weeklyLimitLeftPercent: Double? = nil,
        weeklyLeftPercent: Double? = nil,
        limitLeftPercent: Double? = nil,
        remainingPercent: Double? = nil,
        weeklyLimitLeftDisplay: String? = nil,
        weeklyLeftDisplay: String? = nil,
        creditsUsedPercent: Double? = nil,
        creditsUsedDisplay: String? = nil,
        prepaidBalanceUSD: Double? = nil,
        resetAtText: String? = nil,
        weeklyResetAtText: String? = nil,
        nextResetText: String? = nil,
        resetAt: String? = nil,
        weeklyResetAt: String? = nil,
        nextResetAt: String? = nil,
        periodStartAt: String? = nil,
        periodEndAt: String? = nil,
        limitWindowSeconds: Double? = nil,
        planLabel: String? = nil,
        payAsYouGoEnabled: Bool? = nil,
        refreshedAt: String? = nil,
        confidence: String? = nil
    ) {
        self.usageKind = usageKind
        self.weeklyLimitUsedPercent = weeklyLimitUsedPercent
        self.weeklyUsedPercent = weeklyUsedPercent
        self.limitUsedPercent = limitUsedPercent
        self.usedPercent = usedPercent
        self.weeklyLimitUsedDisplay = weeklyLimitUsedDisplay
        self.weeklyUsedDisplay = weeklyUsedDisplay
        self.weeklyLimitLeftPercent = weeklyLimitLeftPercent
        self.weeklyLeftPercent = weeklyLeftPercent
        self.limitLeftPercent = limitLeftPercent
        self.remainingPercent = remainingPercent
        self.weeklyLimitLeftDisplay = weeklyLimitLeftDisplay
        self.weeklyLeftDisplay = weeklyLeftDisplay
        self.creditsUsedPercent = creditsUsedPercent
        self.creditsUsedDisplay = creditsUsedDisplay
        self.prepaidBalanceUSD = prepaidBalanceUSD
        self.resetAtText = resetAtText
        self.weeklyResetAtText = weeklyResetAtText
        self.nextResetText = nextResetText
        self.resetAt = resetAt
        self.weeklyResetAt = weeklyResetAt
        self.nextResetAt = nextResetAt
        self.periodStartAt = periodStartAt
        self.periodEndAt = periodEndAt
        self.limitWindowSeconds = limitWindowSeconds
        self.planLabel = planLabel
        self.payAsYouGoEnabled = payAsYouGoEnabled
        self.refreshedAt = refreshedAt
        self.confidence = confidence
    }

    private enum CodingKeys: String, CodingKey {
        case usageKind
        case weeklyLimitUsedPercent
        case weeklyUsedPercent
        case limitUsedPercent
        case usedPercent
        case weeklyLimitUsedDisplay
        case weeklyUsedDisplay
        case weeklyLimitLeftPercent
        case weeklyLeftPercent
        case limitLeftPercent
        case remainingPercent
        case weeklyLimitLeftDisplay
        case weeklyLeftDisplay
        case creditsUsedPercent
        case creditsUsedDisplay
        case prepaidBalanceUSD
        case resetAtText
        case weeklyResetAtText
        case nextResetText
        case resetAt
        case weeklyResetAt
        case nextResetAt
        case periodStartAt
        case periodEndAt
        case limitWindowSeconds
        case planLabel
        case payAsYouGoEnabled
        case refreshedAt
        case confidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        usageKind = try container.decodeIfPresent(String.self, forKey: .usageKind)
        weeklyLimitUsedPercent = Self.decodeFlexibleDouble(container, .weeklyLimitUsedPercent)
        weeklyUsedPercent = Self.decodeFlexibleDouble(container, .weeklyUsedPercent)
        limitUsedPercent = Self.decodeFlexibleDouble(container, .limitUsedPercent)
        usedPercent = Self.decodeFlexibleDouble(container, .usedPercent)
        weeklyLimitUsedDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyLimitUsedDisplay)
        weeklyUsedDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyUsedDisplay)
        weeklyLimitLeftPercent = Self.decodeFlexibleDouble(container, .weeklyLimitLeftPercent)
        weeklyLeftPercent = Self.decodeFlexibleDouble(container, .weeklyLeftPercent)
        limitLeftPercent = Self.decodeFlexibleDouble(container, .limitLeftPercent)
        remainingPercent = Self.decodeFlexibleDouble(container, .remainingPercent)
        weeklyLimitLeftDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyLimitLeftDisplay)
        weeklyLeftDisplay = try container.decodeIfPresent(String.self, forKey: .weeklyLeftDisplay)
        creditsUsedPercent = Self.decodeFlexibleDouble(container, .creditsUsedPercent)
        creditsUsedDisplay = try container.decodeIfPresent(String.self, forKey: .creditsUsedDisplay)
        prepaidBalanceUSD = Self.decodeFlexibleDouble(container, .prepaidBalanceUSD)
        resetAtText = try container.decodeIfPresent(String.self, forKey: .resetAtText)
        weeklyResetAtText = try container.decodeIfPresent(String.self, forKey: .weeklyResetAtText)
        nextResetText = try container.decodeIfPresent(String.self, forKey: .nextResetText)
        resetAt = try container.decodeIfPresent(String.self, forKey: .resetAt)
        weeklyResetAt = try container.decodeIfPresent(String.self, forKey: .weeklyResetAt)
        nextResetAt = try container.decodeIfPresent(String.self, forKey: .nextResetAt)
        periodStartAt = try container.decodeIfPresent(String.self, forKey: .periodStartAt)
        periodEndAt = try container.decodeIfPresent(String.self, forKey: .periodEndAt)
        limitWindowSeconds = Self.decodeFlexibleDouble(container, .limitWindowSeconds)
        planLabel = try container.decodeIfPresent(String.self, forKey: .planLabel)
        payAsYouGoEnabled = Self.decodeFlexibleBool(container, .payAsYouGoEnabled)
        refreshedAt = try container.decodeIfPresent(String.self, forKey: .refreshedAt)
        confidence = try container.decodeIfPresent(String.self, forKey: .confidence)
    }

    var isObserved: Bool {
        (confidence ?? "observed").lowercased() == "observed"
    }

    var resolvedPlanName: String {
        guard let plan = planLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !plan.isEmpty else {
            return "Grok"
        }
        return plan
    }

    private static func decodeFlexibleDouble(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) -> Double? {
        if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
            return value
        }
        guard let string = try? container.decodeIfPresent(String.self, forKey: key) else {
            return nil
        }
        let normalized = string
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "<> ").union(.whitespacesAndNewlines))
        return Double(normalized)
    }

    private static func decodeFlexibleBool(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) -> Bool? {
        if let value = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return value
        }
        guard let string = try? container.decodeIfPresent(String.self, forKey: key) else {
            return nil
        }
        switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "enabled", "on", "yes":
            return true
        case "false", "disabled", "off", "no":
            return false
        default:
            return nil
        }
    }
}

nonisolated enum GrokUsageWindowMapper {
    static func usageCreditBalances(from snapshot: GrokUsageSnapshot) -> [QuotaBalance] {
        guard snapshot.isObserved, let amount = snapshot.prepaidBalanceUSD,
              amount.isFinite, amount >= 0 else { return [] }
        return [QuotaBalance(label: "Usage Credits", amount: amount, unit: "USD",
                             subtitle: "Remaining purchased credits reported by Grok")]
    }

    static func quotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard snapshot.isObserved else { return nil }
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        if usageKind.contains("weekly") {
            return weeklyQuotaWindow(from: snapshot, now: now)
        }
        if usageKind.contains("credit") {
            return legacyCreditWindow(from: snapshot, now: now)
        }
        if let weeklyWindow = weeklyQuotaWindow(from: snapshot, now: now) {
            return weeklyWindow
        }
        return legacyCreditWindow(from: snapshot, now: now)
    }

    static func weeklyQuotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        let resetText = firstNonEmpty(
            snapshot.weeklyResetAtText,
            snapshot.nextResetText,
            snapshot.resetAtText
        )
        let hasWeeklySignal = usageKind.contains("weekly")
            || snapshot.weeklyLimitUsedPercent != nil
            || snapshot.weeklyUsedPercent != nil
            || snapshot.limitUsedPercent != nil
            || snapshot.usedPercent != nil
            || snapshot.weeklyLimitUsedDisplay?.isEmpty == false
            || snapshot.weeklyUsedDisplay?.isEmpty == false
            || snapshot.weeklyLimitLeftPercent != nil
            || snapshot.weeklyLeftPercent != nil
            || snapshot.limitLeftPercent != nil
            || snapshot.remainingPercent != nil
            || snapshot.weeklyLimitLeftDisplay?.isEmpty == false
            || snapshot.weeklyLeftDisplay?.isEmpty == false
            || resetText?.localizedCaseInsensitiveContains("weekly") == true
        guard hasWeeklySignal else { return nil }

        let directUsed = firstFinite(
            snapshot.weeklyLimitUsedPercent,
            snapshot.weeklyUsedPercent,
            snapshot.limitUsedPercent,
            snapshot.usedPercent,
            parsePercent(firstNonEmpty(snapshot.weeklyLimitUsedDisplay, snapshot.weeklyUsedDisplay))
        )
        let left = firstFinite(
            snapshot.weeklyLimitLeftPercent,
            snapshot.weeklyLeftPercent,
            snapshot.limitLeftPercent,
            snapshot.remainingPercent,
            parsePercent(firstNonEmpty(snapshot.weeklyLimitLeftDisplay, snapshot.weeklyLeftDisplay))
        )

        let usedPercent: Double
        if let directUsed {
            usedPercent = clampedPercent(directUsed)
        } else if let left {
            usedPercent = clampedPercent(100 - left)
        } else {
            return nil
        }

        let resetDate = parseResetDate(
            iso: firstNonEmpty(snapshot.weeklyResetAt, snapshot.nextResetAt, snapshot.resetAt),
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )
        if let resetDate, resetDate < now.addingTimeInterval(-5 * 60) {
            return nil
        }

        return QuotaWindow(
            label: "Weekly",
            windowKind: .weekly,
            used: usedPercent,
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Weekly limit resets \(formatResetText($0))" } ?? "Grok weekly usage limit"
        )
    }

    static func legacyCreditWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard let percent = firstFinite(
            snapshot.creditsUsedPercent,
            parsePercent(snapshot.creditsUsedDisplay)
        ) else {
            return nil
        }

        let resetText = snapshot.resetAtText
        let resetDate = parseResetDate(
            iso: snapshot.resetAt,
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )

        // The old monthly credit snapshot can remain on disk after Grok has
        // switched to weekly quota output. Avoid rendering an expired legacy
        // "Credits" row as if it were current data.
        if let resetDate, resetDate < now {
            return nil
        }
        guard resetDate != nil else { return nil }

        return QuotaWindow(
            label: "Credits",
            windowKind: .sliding,
            used: clampedPercent(percent),
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Resets \(formatResetText($0))" } ?? "Legacy Grok credit meter"
        )
    }

    static func parseResetDate(
        iso: String?,
        text: String?,
        refreshedAt: String?,
        now: Date = Date()
    ) -> Date? {
        if let iso = firstNonEmpty(iso),
           let date = parseISODate(iso) {
            return date
        }

        guard let text = firstNonEmpty(text) else { return nil }
        let reference: Date
        if let refreshedAt, let parsedRefreshedAt = parseISODate(refreshedAt) {
            reference = parsedRefreshedAt
        } else {
            reference = now
        }
        return parsePacificResetText(text, reference: reference)
    }

    static func parsePercent(_ value: String?) -> Double? {
        guard var value = firstNonEmpty(value) else { return nil }
        value = value.replacingOccurrences(of: ",", with: "")
        guard let match = value.range(
            of: #"[<>]?\s*([0-9]+(?:\.[0-9]+)?)\s*%"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let raw = String(value[match])
            .replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(raw)
    }

    private static func parseISODate(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private static func parsePacificResetText(_ value: String, reference: Date) -> Date? {
        let cleaned = formatResetText(value)
            .replacingOccurrences(
                of: #"(?i)^(next\s+reset|resets?)\s*:?\s*"#,
                with: "",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let regex = try? NSRegularExpression(
            pattern: #"^([A-Za-z]+)\s+(\d{1,2}),?\s+(\d{1,2}):(\d{2})\s*(PT|PST|PDT)$"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let nsRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard let match = regex.firstMatch(in: cleaned, range: nsRange),
              match.numberOfRanges == 6,
              let monthRange = Range(match.range(at: 1), in: cleaned),
              let dayRange = Range(match.range(at: 2), in: cleaned),
              let hourRange = Range(match.range(at: 3), in: cleaned),
              let minuteRange = Range(match.range(at: 4), in: cleaned),
              let month = monthNumber(String(cleaned[monthRange])),
              let day = Int(cleaned[dayRange]),
              let hour = Int(cleaned[hourRange]),
              let minute = Int(cleaned[minuteRange]) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        let referenceYear = calendar.component(.year, from: reference)

        func makeDate(year: Int) -> Date? {
            var components = DateComponents()
            components.calendar = calendar
            components.timeZone = calendar.timeZone
            components.year = year
            components.month = month
            components.day = day
            components.hour = hour
            components.minute = minute
            return calendar.date(from: components)
        }

        guard var date = makeDate(year: referenceYear) else { return nil }
        if date <= reference.addingTimeInterval(-60 * 60),
           let nextYear = makeDate(year: referenceYear + 1) {
            date = nextYear
        }
        return date
    }

    private static func monthNumber(_ value: String) -> Int? {
        let key = value.prefix(3).lowercased()
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: String(key)) else { return nil }
        return index + 1
    }

    private static func formatResetText(_ value: String) -> String {
        value
            .replacingOccurrences(
                of: #"([A-Za-z])(\d)"#,
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"(\d)([A-Za-z]{2,})"#,
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #",(?=\S)"#,
                with: ", ",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for value in values {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                continue
            }
            return trimmed
        }
        return nil
    }

    private static func firstFinite(_ values: Double?...) -> Double? {
        for value in values {
            guard let value, value.isFinite else { continue }
            return value
        }
        return nil
    }

    private static func clampedPercent(_ value: Double) -> Double {
        min(max(value, 0), 100)
    }
}

nonisolated enum GrokCLIUsageParser {
    private struct RegexMatch {
        let values: [String?]

        subscript(_ index: Int) -> String? {
            guard values.indices.contains(index) else { return nil }
            return values[index]
        }
    }

    static func parse(_ rawText: String, refreshedAt: Date = Date()) -> GrokUsageSnapshot {
        let text = stripANSI(rawText)
        let refreshedAtText = isoString(refreshedAt)

        if let weeklySnapshot = parseWeeklySnapshot(text, refreshedAt: refreshedAt, refreshedAtText: refreshedAtText) {
            return weeklySnapshot
        }

        if let legacySnapshot = parseLegacyCreditSnapshot(text, refreshedAt: refreshedAt, refreshedAtText: refreshedAtText) {
            return legacySnapshot
        }

        return GrokUsageSnapshot(
            usageKind: nil,
            refreshedAt: refreshedAtText,
            confidence: "unavailable"
        )
    }

    static func stripANSI(_ input: String) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0

        while index < scalars.count {
            let scalar = scalars[index]

            if scalar.value == 0x1B {
                index += 1
                guard index < scalars.count else { break }

                let marker = scalars[index].value
                switch marker {
                case 0x5B: // CSI
                    index += 1
                    while index < scalars.count {
                        let value = scalars[index].value
                        index += 1
                        if value >= 0x40 && value <= 0x7E {
                            break
                        }
                    }
                case 0x5D: // OSC
                    index += 1
                    while index < scalars.count {
                        if scalars[index].value == 0x07 {
                            index += 1
                            break
                        }
                        if scalars[index].value == 0x1B,
                           index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                case 0x50: // DCS
                    index += 1
                    while index < scalars.count {
                        if scalars[index].value == 0x1B,
                           index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                default:
                    index += 1
                }
                continue
            }

            switch scalar.value {
            case 0x0D:
                output.append(UnicodeScalar(0x0A)!)
            case 0x08:
                if !output.isEmpty {
                    output.removeLast()
                }
            case 0x00...0x07, 0x0B...0x1F, 0x7F:
                break
            default:
                output.append(scalar)
            }
            index += 1
        }

        return String(output)
    }

    private static func parseWeeklySnapshot(
        _ text: String,
        refreshedAt: Date,
        refreshedAtText: String
    ) -> GrokUsageSnapshot? {
        let usedMatch = firstMatch(
            #"Weekly\s*limit\s*:\s*(<\s*)?([0-9]+(?:\.[0-9]+)?)\s*%"#,
            in: text
        )
        let leftMatch = firstMatch(
            #"Weekly\s*limit\s*left\s*:\s*(<\s*)?([0-9]+(?:\.[0-9]+)?)\s*%"#,
            in: text
        )

        guard usedMatch != nil || leftMatch != nil else {
            return nil
        }

        let directUsed = usedMatch.flatMap { percentValue(lessThanPrefix: $0[1], rawValue: $0[2]) }
        let left = leftMatch.flatMap { percentValue(lessThanPrefix: $0[1], rawValue: $0[2]) }
        let used = directUsed ?? left.map { 100 - $0 }
        let resetText = resetText(from: text)
        let resetAt = resetText.flatMap {
            GrokUsageWindowMapper.parseResetDate(
                iso: nil,
                text: $0,
                refreshedAt: refreshedAtText,
                now: refreshedAt
            )
        }

        return GrokUsageSnapshot(
            usageKind: "weekly_limit",
            weeklyLimitUsedPercent: used.map(clampedPercent),
            weeklyLimitUsedDisplay: usedMatch.map { percentDisplay(lessThanPrefix: $0[1], rawValue: $0[2]) }
                ?? used.map(usedDisplayFromInvertedLeft),
            weeklyLimitLeftPercent: left.map(clampedPercent),
            weeklyLimitLeftDisplay: leftMatch.map { percentDisplay(lessThanPrefix: $0[1], rawValue: $0[2]) },
            prepaidBalanceUSD: prepaidBalanceUSD(in: text),
            resetAtText: resetText,
            weeklyResetAtText: resetText,
            nextResetText: resetText,
            resetAt: resetAt.map(isoString),
            weeklyResetAt: resetAt.map(isoString),
            nextResetAt: resetAt.map(isoString),
            limitWindowSeconds: 7 * 24 * 60 * 60,
            refreshedAt: refreshedAtText,
            confidence: "observed"
        )
    }

    private static func parseLegacyCreditSnapshot(
        _ text: String,
        refreshedAt: Date,
        refreshedAtText: String
    ) -> GrokUsageSnapshot? {
        let creditsMatch = firstMatch(
            #"Credits\s*used\s*:\s*(<\s*)?([0-9]+(?:\.[0-9]+)?)\s*%"#,
            in: text
        )
        let fallbackUsedMatch = creditsMatch == nil
            ? firstMatch(#"\b([0-9]+(?:\.[0-9]+)?)\s*%\s+used\b"#, in: text)
            : nil

        let creditsUsed = creditsMatch.flatMap { percentValue(lessThanPrefix: $0[1], rawValue: $0[2]) }
            ?? fallbackUsedMatch.flatMap { percentValue(lessThanPrefix: nil, rawValue: $0[1]) }

        guard let creditsUsed else {
            return nil
        }

        let resetText = resetText(from: text)
        let resetAt = resetText.flatMap {
            GrokUsageWindowMapper.parseResetDate(
                iso: nil,
                text: $0,
                refreshedAt: refreshedAtText,
                now: refreshedAt
            )
        }

        return GrokUsageSnapshot(
            usageKind: "subscription_credits",
            creditsUsedPercent: clampedPercent(creditsUsed),
            creditsUsedDisplay: creditsMatch.map { percentDisplay(lessThanPrefix: $0[1], rawValue: $0[2]) }
                ?? "\(compactPercent(creditsUsed))%",
            prepaidBalanceUSD: prepaidBalanceUSD(in: text),
            resetAtText: resetText,
            resetAt: resetAt.map(isoString),
            limitWindowSeconds: 30 * 24 * 60 * 60,
            refreshedAt: refreshedAtText,
            confidence: "observed"
        )
    }

    /// The official CLI prints purchased USD credits separately from the quota percentage.
    /// Cursor-painted output can join labels after ANSI removal, so no line boundary is required.
    private static func prepaidBalanceUSD(in text: String) -> Double? {
        guard let raw = firstMatch(#"Credits\s*:\s*\$([0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?)(?![0-9.,])"#, in: text)?[1],
              let amount = Double(raw.replacingOccurrences(of: ",", with: "")),
              amount.isFinite else { return nil }
        return amount
    }

    private static func resetText(from text: String) -> String? {
        guard let match = firstMatch(
            #"\b(?:Next\s*reset|Resets?)\s*:?\s*([A-Za-z]+)\s*(\d{1,2}),?\s*(\d{1,2}):(\d{2})\s*(PT|PST|PDT)"#,
            in: text
        ) else {
            return nil
        }

        guard let month = match[1],
              let day = match[2],
              let hour = match[3],
              let minute = match[4],
              let timeZone = match[5] else {
            return nil
        }
        return "\(month) \(day), \(hour):\(minute) \(timeZone)"
    }

    private static func firstMatch(_ pattern: String, in text: String) -> RegexMatch? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }

        var values: [String?] = []
        values.reserveCapacity(match.numberOfRanges)
        for index in 0..<match.numberOfRanges {
            let range = match.range(at: index)
            guard range.location != NSNotFound,
                  let swiftRange = Range(range, in: text) else {
                values.append(nil)
                continue
            }
            values.append(String(text[swiftRange]))
        }
        return RegexMatch(values: values)
    }

    private static func percentValue(lessThanPrefix: String?, rawValue: String?) -> Double? {
        guard let rawValue, let value = Double(rawValue) else { return nil }
        if lessThanPrefix?.contains("<") == true {
            return min(value, 0.5)
        }
        return value
    }

    private static func percentDisplay(lessThanPrefix: String?, rawValue: String?) -> String {
        let prefix = lessThanPrefix?.contains("<") == true ? "<" : ""
        return "\(prefix)\(rawValue ?? "0")%"
    }

    private static func usedDisplayFromInvertedLeft(_ value: Double) -> String {
        if value >= 99.5 {
            return ">99%"
        }
        return "\(compactPercent(value))%"
    }

    private static func compactPercent(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.005 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", value)
    }

    private static func clampedPercent(_ value: Double) -> Double {
        min(max(value, 0), 100)
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

enum GrokCLIUsageProbe {
    static func fetchSnapshot(credentials: ProviderCredential?) async -> GrokUsageSnapshot? {
        #if os(macOS)
        guard let access = GrokCLIUsageAccess.resolve(credentials: credentials) else {
            return nil
        }
        defer { access.stop() }
        let cliSnapshot = runGrokUsageProbe(binaryURL: access.binaryURL, grokHomeURL: access.rootURL)
        let billingSnapshot = GrokLocalBillingLogReader.latestSnapshot(rootURL: access.rootURL)
        if var billingSnapshot,
           GrokUsageWindowMapper.quotaWindow(from: billingSnapshot) != nil {
            // Older log schemas can omit a balance that the same CLI probe displayed.
            billingSnapshot.prepaidBalanceUSD = billingSnapshot.prepaidBalanceUSD ?? cliSnapshot?.prepaidBalanceUSD
            return billingSnapshot
        }
        return cliSnapshot
        #else
        return nil
        #endif
    }
}

#if os(macOS)
private struct GrokCLIUsageAccess {
    let rootURL: URL
    let binaryURL: URL
    let stop: () -> Void

    static func resolve(credentials: ProviderCredential?) -> GrokCLIUsageAccess? {
        if let bookmarkData = credentialBookmarkData(credentials),
           let scoped = resolveBookmark(bookmarkData) {
            let rootURL = normalizedGrokRootURL(from: scoped.url)
            if let binaryURL = findGrokBinary(in: rootURL) {
                return GrokCLIUsageAccess(rootURL: rootURL, binaryURL: binaryURL, stop: scoped.stop)
            }
            scoped.stop()
        }

        if let endpoint = credentials?.normalizedCustomEndpoint {
            let rootURL = normalizedGrokRootURL(from: URL(fileURLWithPath: endpoint))
            let didStart = rootURL.startAccessingSecurityScopedResource()
            if let binaryURL = findGrokBinary(in: rootURL) {
                return GrokCLIUsageAccess(rootURL: rootURL, binaryURL: binaryURL) {
                    if didStart {
                        rootURL.stopAccessingSecurityScopedResource()
                    }
                }
            }
            if didStart {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }

        if let home = detectedHomeDirectory() {
            let rootURL = home.appendingPathComponent(".grok")
            if let binaryURL = findGrokBinary(in: rootURL) {
                return GrokCLIUsageAccess(rootURL: rootURL, binaryURL: binaryURL, stop: {})
            }
        }

        return nil
    }

    private static func credentialBookmarkData(_ credentials: ProviderCredential?) -> Data? {
        if let bookmarkData = credentials?.bookmarkData {
            return bookmarkData
        }
        guard let bookmarkBase64 = credentials?.extraFields?["bookmarkData"] else {
            return nil
        }
        return Data(base64Encoded: bookmarkBase64)
    }

    private static func resolveBookmark(_ bookmarkData: Data) -> (url: URL, stop: () -> Void)? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        if isStale {
            print("[GrokCLIUsage] Grok folder bookmark is stale; re-importing ~/.grok is recommended")
        }

        let didStart = url.startAccessingSecurityScopedResource()
        return (url, {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        })
    }

    private static func normalizedGrokRootURL(from selectedURL: URL) -> URL {
        let fileManager = FileManager.default
        let resourceValues = try? selectedURL.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = resourceValues?.isDirectory ?? selectedURL.hasDirectoryPath

        if isDirectory {
            if selectedURL.lastPathComponent == "bin" || selectedURL.lastPathComponent == "downloads" {
                return selectedURL.deletingLastPathComponent()
            }
            return selectedURL
        }

        let parent = selectedURL.deletingLastPathComponent()
        if parent.lastPathComponent == "bin" || parent.lastPathComponent == "downloads" {
            return parent.deletingLastPathComponent()
        }

        if fileManager.fileExists(atPath: parent.appendingPathComponent("bin/grok").path) {
            return parent
        }
        return parent
    }

    private static func findGrokBinary(in rootURL: URL) -> URL? {
        let fileManager = FileManager.default
        let binURL = rootURL.appendingPathComponent("bin/grok")
        if fileManager.fileExists(atPath: binURL.path) || fileManager.isExecutableFile(atPath: binURL.path) {
            return binURL
        }

        let downloadsURL = rootURL.appendingPathComponent("downloads")
        guard let candidates = try? fileManager.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        return candidates
            .filter { $0.lastPathComponent.hasPrefix("grok-") }
            .sorted { lhs, rhs in
                let lhsRank = grokDownloadRank(lhs.lastPathComponent)
                let rhsRank = grokDownloadRank(rhs.lastPathComponent)
                if lhsRank != rhsRank { return isNewerVersion(lhsRank, than: rhsRank) }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    /// Sort key for a Grok download name, newest first.
    ///
    /// Comparing the names as strings picks the wrong binary as soon as a
    /// version reaches two digits: `grok-1.0.9` outranks `grok-1.0.40`
    /// lexically, so a stale CLI would be preferred indefinitely and the user
    /// would see it as the provider simply not improving. Splitting the dotted
    /// version into numbers fixes that, and keeping the name as a tiebreak
    /// preserves the old ordering for names that carry no version at all.
    ///
    /// The names also carry an architecture (`…-macos-aarch64`), which this
    /// deliberately does not yet consider: a universal binary running its
    /// x86_64 slice should prefer the x86_64 download, but there is no Intel
    /// build to be wrong for until the deployment-target decision lands.
    private static func grokDownloadRank(_ name: String) -> [Int] {
        // Anchored to the digits immediately after the "grok-" prefix. An
        // unanchored digit run matches the "64" in "…-macos-aarch64", which
        // would rank an unversioned download above every real one.
        let afterPrefix = name.hasPrefix("grok-") ? String(name.dropFirst("grok-".count)) : name
        guard let range = afterPrefix.range(of: #"\A\d+(?:\.\d+)*"#, options: .regularExpression) else {
            return []
        }
        return afterPrefix[range].split(separator: ".").compactMap { Int($0) }
    }

    /// Whether `lhs` is a newer version than `rhs`.
    ///
    /// `[Int]` is not `Comparable` in Swift, so the element-wise walk has to be
    /// written out. Differing component counts fall through to the length
    /// check, which makes "1.2.3" newer than "1.2" and puts a name carrying no
    /// version at all below every versioned one.
    private static func isNewerVersion(_ lhs: [Int], than rhs: [Int]) -> Bool {
        for (lhsPart, rhsPart) in zip(lhs, rhs) where lhsPart != rhsPart {
            return lhsPart > rhsPart
        }
        return lhs.count > rhs.count
    }

    private static func detectedHomeDirectory() -> URL? {
        if let pw = getpwuid(getuid())?.pointee,
           let homeCString = pw.pw_dir {
            return URL(fileURLWithPath: String(cString: homeCString), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }
}

private struct GrokTerminalQueryState {
    var answeredCursorPosition = false
    var answeredXtermVersion = false
    var answeredPrimaryAttributes = false
    var answeredSecondaryAttributes = false
}

private func runGrokUsageProbe(binaryURL: URL, grokHomeURL: URL) -> GrokUsageSnapshot? {
    let fileManager = FileManager.default
    let tempURL = fileManager.temporaryDirectory
        .appendingPathComponent("limit-counter-grok-\(UUID().uuidString)", isDirectory: true)
    try? fileManager.createDirectory(at: tempURL, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: tempURL) }

    var masterFD: Int32 = -1
    var slaveFD: Int32 = -1
    var terminalSize = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    guard openpty(&masterFD, &slaveFD, nil, nil, &terminalSize) == 0 else {
        print("[GrokCLIUsage] openpty failed")
        return nil
    }
    defer {
        if masterFD >= 0 {
            close(masterFD)
        }
    }

    let process = Process()
    process.executableURL = binaryURL
    process.arguments = ["--no-auto-update", "--no-alt-screen"]
    process.currentDirectoryURL = tempURL
    process.environment = ProcessInfo.processInfo.environment.merging([
        "GROK_HOME": grokHomeURL.path,
        "TERM": "xterm-256color",
        "NO_COLOR": "1",
        "GROK_DISABLE_AUTOUPDATER": "1"
    ]) { _, new in new }

    let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
    process.standardInput = slaveHandle
    process.standardOutput = slaveHandle
    process.standardError = slaveHandle

    do {
        try process.run()
        slaveHandle.closeFile()
    } catch {
        print("[GrokCLIUsage] Failed to launch grok CLI: \(error.localizedDescription)")
        slaveHandle.closeFile()
        return nil
    }
    defer {
        if process.isRunning {
            process.terminate()
            usleep(200_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    let flags = fcntl(masterFD, F_GETFL)
    if flags >= 0 {
        _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
    }

    var data = Data()
    var queryState = GrokTerminalQueryState()
    let startedAt = Date()
    let deadline = startedAt.addingTimeInterval(12)
    var sentUsageCommand = false
    var sentFallbackEnter = false

    while Date() < deadline {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bufferCount = buffer.count
        let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer in
            read(masterFD, rawBuffer.baseAddress, bufferCount)
        }

        if bytesRead > 0 {
            data.append(contentsOf: buffer.prefix(Int(bytesRead)))
        }

        let rawText = String(decoding: data, as: UTF8.self)
        respondToGrokTerminalQueries(in: rawText, masterFD: masterFD, state: &queryState)

        let elapsed = Date().timeIntervalSince(startedAt)
        let cleanText = GrokCLIUsageParser.stripANSI(rawText)

        if !sentUsageCommand, elapsed >= 1.8 {
            writePTYString("/usage\r", to: masterFD)
            sentUsageCommand = true
        }

        if sentUsageCommand,
           !sentFallbackEnter,
           elapsed >= 4.0,
           !hasFullGrokUsageScreen(cleanText) {
            writePTYString("\r", to: masterFD)
            sentFallbackEnter = true
        }

        if hasFullGrokUsageScreen(cleanText) {
            let snapshot = GrokCLIUsageParser.parse(rawText)
            if GrokUsageWindowMapper.quotaWindow(from: snapshot) != nil {
                return snapshot
            }
        }

        usleep(100_000)
    }

    let snapshot = GrokCLIUsageParser.parse(String(decoding: data, as: UTF8.self))
    if GrokUsageWindowMapper.quotaWindow(from: snapshot) != nil {
        return snapshot
    }
    return nil
}

private func hasFullGrokUsageScreen(_ text: String) -> Bool {
    let compact = text
        .lowercased()
        .replacingOccurrences(of: #"[\s\u{00A0}]"#, with: "", options: .regularExpression)
    return compact.contains("weeklylimit:")
        || compact.contains("creditsused:")
        || compact.contains("nextreset:")
}

private func respondToGrokTerminalQueries(
    in rawText: String,
    masterFD: Int32,
    state: inout GrokTerminalQueryState
) {
    if !state.answeredCursorPosition, rawText.contains("\u{001B}[6n") {
        writePTYString("\u{001B}[1;1R", to: masterFD)
        state.answeredCursorPosition = true
    }

    if !state.answeredXtermVersion,
       (rawText.contains("\u{001B}[>q") || rawText.contains("\u{001B}[>0q")) {
        writePTYString("\u{001B}P>|LimitCounter 1.0\u{001B}\\", to: masterFD)
        state.answeredXtermVersion = true
    }

    if !state.answeredSecondaryAttributes, rawText.contains("\u{001B}[>c") {
        writePTYString("\u{001B}[>0;276;0c", to: masterFD)
        state.answeredSecondaryAttributes = true
    }

    if !state.answeredPrimaryAttributes, rawText.contains("\u{001B}[c") {
        writePTYString("\u{001B}[?1;2c", to: masterFD)
        state.answeredPrimaryAttributes = true
    }
}

private func writePTYString(_ string: String, to fd: Int32) {
    let bytes = Array(string.utf8)
    bytes.withUnsafeBufferPointer { pointer in
        guard let baseAddress = pointer.baseAddress else { return }
        _ = write(fd, baseAddress, pointer.count)
    }
}
#endif

nonisolated enum GrokLocalBillingLogReader {
    private static let maxTailBytes: UInt64 = 1_000_000

    static func latestSnapshot(rootURL: URL, now: Date = Date()) -> GrokUsageSnapshot? {
        let logURL = rootURL.appendingPathComponent("logs/unified.jsonl")
        guard let text = readTailText(from: logURL) else {
            return nil
        }

        let decoder = JSONDecoder()
        let entries = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line -> BillingLogEntry? in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? decoder.decode(BillingLogEntry.self, from: data)
            }

        for index in entries.indices.reversed() {
            let entry = entries[index]
            guard entry.messageContainsBillingConfig else {
                continue
            }
            let priorUsage = mostRecentUsagePercent(
                before: index,
                in: entries,
                matchingPeriodOf: entry
            )
            if let snapshot = snapshot(from: entry, priorUsageInSamePeriod: priorUsage, now: now) {
                return snapshot
            }
        }

        return nil
    }

    private static func readTailText(from url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        let fileSize = size.uint64Value
        let offset = fileSize > maxTailBytes ? fileSize - maxTailBytes : 0
        do {
            try handle.seek(toOffset: offset)
            let data = handle.readDataToEndOfFile()
            guard !data.isEmpty else { return nil }
            var text = String(decoding: data, as: UTF8.self)
            if offset > 0, let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            return text
        } catch {
            return nil
        }
    }

    private static func snapshot(
        from entry: BillingLogEntry,
        priorUsageInSamePeriod: Double?,
        now: Date
    ) -> GrokUsageSnapshot? {
        guard let config = entry.ctx?.config else {
            return nil
        }

        let periodType = config.currentPeriod?.type?.uppercased() ?? ""
        let periodStart = firstNonEmpty(config.currentPeriod?.start, config.billingPeriodStart)
        let periodEnd = firstNonEmpty(config.currentPeriod?.end, config.billingPeriodEnd)
        let periodStartDate = periodStart.flatMap(parseISODate)
        let periodEndDate = periodEnd.flatMap(parseISODate)
        let isWeekly = periodType.contains("WEEKLY")
            || periodDurationSeconds(start: periodStartDate, end: periodEndDate).map { $0 <= 8 * 24 * 60 * 60 } == true
        let used: Double
        if let reportedUsage = config.creditUsagePercent {
            used = reportedUsage
        } else if let priorUsageInSamePeriod {
            // A missing value later in the same period is a transient omission,
            // not evidence that usage reset again.
            used = priorUsageInSamePeriod
        } else {
            // A dated billing period alone says nothing about consumption.
            // Let the CLI or the last observed reading supply the percentage.
            return nil
        }
        let refreshedAtDate = entry.ts.flatMap(parseISODate) ?? now
        let refreshedAt = isoString(refreshedAtDate)
        let resetAt = periodEndDate.map(isoString) ?? periodEnd
        let windowSeconds = periodDurationSeconds(start: periodStartDate, end: periodEndDate)

        if isWeekly {
            return GrokUsageSnapshot(
                usageKind: "weekly_limit",
                weeklyLimitUsedPercent: clampedPercent(used),
                weeklyLimitUsedDisplay: "\(compactPercent(used))%",
                prepaidBalanceUSD: config.prepaidBalance.map { abs($0.val) / 100 },
                resetAt: resetAt,
                weeklyResetAt: resetAt,
                nextResetAt: resetAt,
                periodStartAt: periodStartDate.map(isoString) ?? periodStart,
                periodEndAt: resetAt,
                limitWindowSeconds: windowSeconds ?? 7 * 24 * 60 * 60,
                planLabel: entry.ctx?.subscriptionTier,
                refreshedAt: refreshedAt,
                confidence: "observed"
            )
        }

        return GrokUsageSnapshot(
            usageKind: "subscription_credits",
            creditsUsedPercent: clampedPercent(used),
            creditsUsedDisplay: "\(compactPercent(used))%",
            prepaidBalanceUSD: config.prepaidBalance.map { abs($0.val) / 100 },
            resetAt: resetAt,
            periodStartAt: periodStartDate.map(isoString) ?? periodStart,
            periodEndAt: resetAt,
            limitWindowSeconds: windowSeconds ?? 30 * 24 * 60 * 60,
            planLabel: entry.ctx?.subscriptionTier,
            refreshedAt: refreshedAt,
            confidence: "observed"
        )
    }

    private static func mostRecentUsagePercent(
        before index: Int,
        in entries: [BillingLogEntry],
        matchingPeriodOf entry: BillingLogEntry
    ) -> Double? {
        guard index > entries.startIndex,
              let targetConfig = entry.ctx?.config else {
            return nil
        }

        for previous in entries[..<index].reversed() {
            guard previous.messageContainsBillingConfig,
                  let previousConfig = previous.ctx?.config,
                  sameBillingPeriod(previousConfig, targetConfig),
                  let usage = previousConfig.creditUsagePercent else {
                continue
            }
            return usage
        }
        return nil
    }

    private static func sameBillingPeriod(_ lhs: BillingConfig, _ rhs: BillingConfig) -> Bool {
        let lhsStart = firstNonEmpty(lhs.currentPeriod?.start, lhs.billingPeriodStart)
        let lhsEnd = firstNonEmpty(lhs.currentPeriod?.end, lhs.billingPeriodEnd)
        let rhsStart = firstNonEmpty(rhs.currentPeriod?.start, rhs.billingPeriodStart)
        let rhsEnd = firstNonEmpty(rhs.currentPeriod?.end, rhs.billingPeriodEnd)

        guard lhsStart != nil || lhsEnd != nil,
              rhsStart != nil || rhsEnd != nil else {
            return false
        }
        return lhsStart == rhsStart && lhsEnd == rhsEnd
    }

    private static func periodDurationSeconds(start: Date?, end: Date?) -> Double? {
        guard let start, let end, end > start else { return nil }
        return end.timeIntervalSince(start)
    }

    private static func parseISODate(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func compactPercent(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.005 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", value)
    }

    private static func clampedPercent(_ value: Double) -> Double {
        min(max(value, 0), 100)
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for value in values {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                continue
            }
            return trimmed
        }
        return nil
    }

    private struct BillingLogEntry: Decodable {
        let ts: String?
        let msg: String?
        let ctx: BillingContext?

        var messageContainsBillingConfig: Bool {
            msg?.localizedCaseInsensitiveContains("billing: fetched credits config") == true
        }
    }

    private struct BillingContext: Decodable {
        let config: BillingConfig?
        let subscriptionTier: String?
    }

    // Grok's proto stores USD cents and omits `val` for an explicit zero.
    private struct BillingCent: Decodable {
        let val: Double
        private enum CodingKeys: String, CodingKey { case val }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if !container.contains(.val) {
                val = 0
            } else if let number = try? container.decode(Double.self, forKey: .val), number.isFinite {
                val = number
            } else if let text = try? container.decode(String.self, forKey: .val),
                      let number = Double(text), number.isFinite {
                val = number
            } else {
                throw DecodingError.dataCorruptedError(forKey: .val, in: container,
                                                       debugDescription: "Invalid Grok credit cents")
            }
        }
    }

    private struct BillingConfig: Decodable {
        let creditUsagePercent: Double?
        let prepaidBalance: BillingCent?
        let currentPeriod: BillingPeriod?
        let billingPeriodStart: String?
        let billingPeriodEnd: String?

        private enum CodingKeys: String, CodingKey {
            case creditUsagePercent
            case prepaidBalance
            case currentPeriod
            case billingPeriodStart
            case billingPeriodEnd
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            creditUsagePercent = Self.decodeFlexibleDouble(container, .creditUsagePercent)
            prepaidBalance = try? container.decode(BillingCent.self, forKey: .prepaidBalance)
            currentPeriod = try container.decodeIfPresent(BillingPeriod.self, forKey: .currentPeriod)
            billingPeriodStart = try container.decodeIfPresent(String.self, forKey: .billingPeriodStart)
            billingPeriodEnd = try container.decodeIfPresent(String.self, forKey: .billingPeriodEnd)
        }

        private static func decodeFlexibleDouble(
            _ container: KeyedDecodingContainer<CodingKeys>,
            _ key: CodingKeys
        ) -> Double? {
            if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
                return value
            }
            guard let string = try? container.decodeIfPresent(String.self, forKey: key) else {
                return nil
            }
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private struct BillingPeriod: Decodable {
        let type: String?
        let start: String?
        let end: String?
    }
}

/// Surfaces xAI Grok usage by running the local `grok` CLI against a
/// user-granted `~/.grok` folder and parsing the interactive `/usage` screen.
/// TaskWraith remains an optional activity/bridge fallback, but the weekly
/// quota meter no longer depends on another app writing `grok-usage-snapshot`.
public struct GrokProviderClient: ProviderClient {
    public let providerID: ProviderID = .grok

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let agbenchData = readTaskWraithGrokData()
        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []
        var planName = "Grok"

        if let cliSnapshot = await GrokCLIUsageProbe.fetchSnapshot(credentials: credentials),
           let cliWindow = GrokUsageWindowMapper.quotaWindow(from: cliSnapshot) {
            planName = cliSnapshot.resolvedPlanName
            windows.append(cliWindow)
            balances = GrokUsageWindowMapper.usageCreditBalances(from: cliSnapshot)
        } else if let bridgeSnapshot = agbenchData.snapshot,
                  let bridgeWindow = GrokUsageWindowMapper.quotaWindow(from: bridgeSnapshot) {
            planName = bridgeSnapshot.resolvedPlanName
            windows.append(bridgeWindow)
            balances = GrokUsageWindowMapper.usageCreditBalances(from: bridgeSnapshot)
        }

        if windows.isEmpty && agbenchData.events.isEmpty {
            throw ProviderFetchError.notConfigured
        }

        let snapshot = QuotaSnapshot(
            providerID: .grok,
            displayName: "Grok",
            planName: planName,
            windows: windows,
            stats: [],
            balances: balances,
            signals: [],
            events: agbenchData.events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: Date()
        )
        let previous = QuotaSnapshotStore.shared.loadSnapshots().first { $0.accountKey == snapshot.accountKey }
        return GrokSnapshotRetention.preservingReading(in: snapshot, previous: previous)
    }

    private func readTaskWraithGrokData() -> (events: [UsageEvent], snapshot: GrokUsageSnapshot?) {
        guard let scoped = AGBenchBookmarkStore.startAccess() else {
            return ([], nil)
        }
        defer { scoped.stop() }

        let events = AGBenchUsageReader.events(forProviderKey: "grok", rootURL: scoped.url)
        let snapshot = readGrokSnapshot(at: grokSnapshotURL(rootURL: scoped.url))
        return (events, snapshot)
    }

    private func grokSnapshotURL(rootURL: URL) -> URL {
        if rootURL.lastPathComponent == "grok-usage-snapshot.json" {
            return rootURL
        }
        return rootURL.appendingPathComponent("grok-usage-snapshot.json")
    }

    private func readGrokSnapshot(at url: URL) -> GrokUsageSnapshot? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(GrokUsageSnapshot.self, from: data)
    }
}

/// Activity-only refreshes do not constitute a quota measurement. Retain
/// the original reading timestamp while still accepting newly captured events.
nonisolated enum GrokSnapshotRetention {
    static func preservingReading(in snapshot: QuotaSnapshot, previous: QuotaSnapshot?) -> QuotaSnapshot {
        guard snapshot.providerID == .grok, snapshot.windows.isEmpty,
              let previous, previous.accountKey == snapshot.accountKey,
              previous.fetchState.isHealthy, !previous.windows.isEmpty else { return snapshot }
        return QuotaSnapshot(
            id: previous.id, providerID: snapshot.providerID, displayName: snapshot.displayName,
            planName: previous.planName, windows: previous.windows, stats: previous.stats,
            balances: previous.balances, signals: [], events: snapshot.events,
            fetchState: previous.fetchState, fetchedAt: previous.fetchedAt,
            accountSlot: snapshot.accountSlot, accountLabel: snapshot.accountLabel,
            accountFingerprint: previous.accountFingerprint
        )
    }
}

/// Every provider implements this protocol.
/// Receives credentials from KeychainService, returns a normalized QuotaSnapshot.
/// Never writes to storage directly — SyncCoordinator does that.
public protocol ProviderClient {
    var providerID: ProviderID { get }
    func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot
}

/// Providers that distinguish manual vs timer-driven refreshes. Callers pass
/// `userInitiated` so the client can apply its own cadence (for example
/// Antigravity's looping quota poll) while still serving cache between polls.
/// A client whose caches, keychain items or local folders differ per account.
/// The coordinator prefers this entry point when a client offers it; clients
/// without per-account state never need to know which slot they serve.
public protocol AccountScopedProviderClient: ProviderClient {
    func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot
}

/// A client whose refresh can succeed with one of its sources down. The sync
/// coordinator shows the reason beside the fresh snapshot, so a partial
/// reading is never silent.
protocol ProviderPartialRefreshReporting {
    func takePartialRefreshWarning() async -> String?
}

public protocol UserInitiatedProviderClient: ProviderClient {
    func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot
}

// MARK: - Heatmap event preservation

/// Content-based key used to dedupe `UsageEvent`s across fetches.
///
/// Crucial detail #1: `UsageEvent.id` is a fresh `UUID()` on every
/// construction, with no provider passing an explicit id. So an
/// id-based dedupe would treat the *same underlying message* as
/// distinct events between (a) what we stored on the previous fetch
/// and (b) what the current fetch re-scanned — leading to silent
/// double-counting on the heatmap that grows on every refresh.
///
/// Crucial detail #2: `tokens` is part of the key for `.message` and
/// `.activity` events, but NOT for `.bucket` events. The two event
/// types have opposite semantics:
///
///   - `.message`: per-API-call delta. Stable across fetches. Helps
///     distinguish two legitimately distinct calls that happen to
///     fall on the same second-resolution timestamp (which can occur
///     during a busy turn). Excluding tokens would silently collapse
///     those into one event.
///
///   - `.bucket`: cumulative daily total (e.g. Gemini's daily-usage
///     endpoint). Grows on every refresh — 5M, 6M, 7M throughout the
///     day. If tokens were in the key each refresh would mint a NEW
///     event and the heatmap's "tokens today" would balloon over the
///     course of a day. Excluding tokens means each daily bucket has
///     a stable key — the fresh event simply replaces the historical
///     one in the merge.
///
/// `.activity` events typically have `tokens == nil` so the choice
/// doesn't matter there; tokens is included only for consistency with
/// `.message`.
private nonisolated struct UsageEventContentKey: Hashable {
    let timestamp: Date
    let type: UsageEvent.EventType
    let model: String?
    let tokens: Double?

    init(_ event: UsageEvent) {
        self.timestamp = event.timestamp
        self.type = event.type
        self.model = event.model
        // See doc comment above for why bucket events drop tokens.
        self.tokens = (event.type == .bucket) ? nil : event.tokens
    }
}

/// Preserves heatmap events across fetches when a provider's data
/// source has a time-window filter that would otherwise drop them.
///
/// Providers like Claude and Kimi scan local transcript files filtered
/// by modification date (typically a 30-day window), so the moment a
/// project goes untouched its events disappear from subsequent
/// snapshots even though they'd still fall within the heatmap's
/// display window. Devin reads only a single `lastSessionDate`
/// pseudo-event that gets overwritten on the next session boundary —
/// same problem, different cause.
///
/// This helper merges the events from the previously-persisted
/// snapshot for the same provider into the freshly-built snapshot,
/// deduped by content key. Trimmed to `lookbackDays` so the array
/// stays bounded — the heatmap displays 30 days but we keep 60 to
/// absorb DST edges and provide buffer if the heatmap window ever
/// grows.
///
/// Everything else on the snapshot (windows, stats, fetchState,
/// fetchedAt, planName, account identity) passes through unchanged so
/// the card keeps reflecting the latest live data.
private func enrichEventsWithHistory(
    _ snapshot: QuotaSnapshot,
    lookbackDays: Int = 60,
    account: ProviderAccountKey? = nil
) -> QuotaSnapshot {
    let horizon = Date().addingTimeInterval(-Double(lookbackDays) * 24 * 60 * 60)
    guard let previous = QuotaSnapshotStore.shared.loadSnapshots()
        .first(where: { previous in
            if let account { return previous.accountKey == account }
            return previous.providerID == snapshot.providerID
        }) else {
        return snapshot
    }

    var seen = Set(snapshot.events.map(UsageEventContentKey.init))
    var combined = snapshot.events
    for event in previous.events where event.timestamp >= horizon {
        if seen.insert(UsageEventContentKey(event)).inserted {
            combined.append(event)
        }
    }

    guard combined.count != snapshot.events.count else {
        return snapshot
    }

    return QuotaSnapshot(
        id: snapshot.id,
        providerID: snapshot.providerID,
        displayName: snapshot.displayName,
        planName: snapshot.planName,
        windows: snapshot.windows,
        stats: snapshot.stats,
        balances: snapshot.balances,
        signals: snapshot.signals,
        events: combined,
        analyticsBuckets: snapshot.analyticsBuckets,
        fetchState: snapshot.fetchState,
        fetchedAt: snapshot.fetchedAt,
        resetCredits: snapshot.resetCredits,
        accountSlot: snapshot.accountSlot,
        accountLabel: snapshot.accountLabel,
        accountFingerprint: snapshot.accountFingerprint
    )
}

/// Opaque credential bag — actual shape varies per provider.
/// These values are entered or imported explicitly by the user and stored in
/// Keychain under providerID.rawValue. The app should not inspect browser
/// cookies or third-party app storage on the user's behalf.
public struct ProviderCredential: Codable {
    public let accessToken: String?
    public let accountIdentifier: String?
    public let customEndpoint: String?
    public let extraFields: [String: String]?
    public let bookmarkData: Data?

    public var normalizedAccessToken: String? {
        accessToken?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var normalizedAccountIdentifier: String? {
        accountIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(
        accessToken: String? = nil,
        accountIdentifier: String? = nil,
        customEndpoint: String? = nil,
        extraFields: [String: String]? = nil,
        bookmarkData: Data? = nil
    ) {
        self.accessToken = accessToken
        self.accountIdentifier = accountIdentifier
        self.customEndpoint = customEndpoint
        self.extraFields = extraFields
        self.bookmarkData = bookmarkData
    }

    private enum CodingKeys: String, CodingKey {
        case accessToken
        case accountIdentifier
        case customEndpoint
        case extraFields
        case bearerToken
        case bookmarkData
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
            ?? container.decodeIfPresent(String.self, forKey: .bearerToken)
        accountIdentifier = try container.decodeIfPresent(String.self, forKey: .accountIdentifier)
        customEndpoint = try container.decodeIfPresent(String.self, forKey: .customEndpoint)
        extraFields = try container.decodeIfPresent([String: String].self, forKey: .extraFields)
        bookmarkData = try container.decodeIfPresent(Data.self, forKey: .bookmarkData)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(accessToken, forKey: .accessToken)
        try container.encodeIfPresent(accountIdentifier, forKey: .accountIdentifier)
        try container.encodeIfPresent(customEndpoint, forKey: .customEndpoint)
        try container.encodeIfPresent(extraFields, forKey: .extraFields)
        try container.encodeIfPresent(bookmarkData, forKey: .bookmarkData)
    }

    public var normalizedCustomEndpoint: String? {
        Self.normalized(customEndpoint)
    }

    public var isEmpty: Bool {
        normalizedAccessToken == nil
            && normalizedAccountIdentifier == nil
            && normalizedCustomEndpoint == nil
            && (extraFields?.isEmpty ?? true)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

nonisolated struct CodexSessionCredentialValues: Equatable {
    let accessToken: String
    let accountIdentifier: String?
}

nonisolated enum CodexSessionCredentialParser {
    static func parse(_ json: [String: Any]) -> CodexSessionCredentialValues? {
        let tokenContainer = json["tokens"] as? [String: Any]
        guard let accessToken = (tokenContainer?["access_token"] as? String)
                ?? (json["access_token"] as? String),
              !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let accountIdentifier = (tokenContainer?["account_id"] as? String)
            ?? (json["account_id"] as? String)
        return CodexSessionCredentialValues(
            accessToken: accessToken,
            accountIdentifier: accountIdentifier
        )
    }
}

// MARK: - Mock Client

/// Returns static mock data. Used in Phase 1 and for Xcode Previews.
public struct MockProviderClient: ProviderClient {
    public let providerID: ProviderID
    private let snapshot: QuotaSnapshot

    public init(snapshot: QuotaSnapshot) {
        self.providerID = snapshot.providerID
        self.snapshot = snapshot
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        // Simulate a brief network delay for realism
        try await Task.sleep(for: .milliseconds(400))
        return snapshot
    }
}

// MARK: - OpenAI Usage Client

/// Real adapter for OpenAI's official organization usage and project rate limit APIs.
/// Requires an OpenAI admin API key plus a project ID entered by the user.
public struct OpenAIUsageProviderClient: ProviderClient {
    public let providerID: ProviderID = .openaiAPI

    private let session: URLSession
    private let decoder = JSONDecoder()
    private let utcCalendar: Calendar

    public init(session: URLSession = .shared) {
        self.session = session
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        self.utcCalendar = calendar
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let credentials else { throw ProviderFetchError.notConfigured }
        guard let adminKey = credentials.normalizedAccessToken else { throw ProviderFetchError.notConfigured }
        guard let projectID = credentials.normalizedAccountIdentifier else {
            throw ProviderFetchError.notConfigured
        }

        let baseURL = try resolvedBaseURL(customEndpoint: credentials.normalizedCustomEndpoint)
        let now = Date()
        let startOfDay = utcCalendar.startOfDay(for: now)
        let startOfMinute = utcCalendar.date(
            from: utcCalendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        ) ?? now
        let thirtyDayStart = utcCalendar.date(byAdding: .day, value: -29, to: startOfDay) ?? startOfDay

        async let rateLimits = fetchRateLimits(
            baseURL: baseURL,
            adminKey: adminKey,
            projectID: projectID
        )

        async let dailyUsagePage = fetchCompletionsUsage(
            baseURL: baseURL,
            adminKey: adminKey,
            startTime: startOfDay,
            endTime: now,
            bucketWidth: "1d",
            limit: 1,
            projectID: projectID
        )

        async let minuteUsagePage = fetchCompletionsUsage(
            baseURL: baseURL,
            adminKey: adminKey,
            startTime: startOfMinute,
            endTime: now,
            bucketWidth: "1m",
            limit: 1,
            projectID: projectID
        )

        async let analyticsBuckets = fetchAnalyticsBuckets(
            baseURL: baseURL,
            adminKey: adminKey,
            projectID: projectID,
            startTime: thirtyDayStart,
            endTime: now,
            now: now
        )

        let (fetchedRateLimits, fetchedDailyUsagePage, fetchedMinuteUsagePage) = try await (
            rateLimits,
            dailyUsagePage,
            minuteUsagePage
        )
        let fetchedAnalyticsBuckets = await analyticsBuckets

        guard !fetchedRateLimits.data.isEmpty else {
            throw ProviderFetchError.parsingError("No project rate limits were returned for this OpenAI project.")
        }

        let dailyUsageByModel = usageByModel(from: fetchedDailyUsagePage.data)
        let minuteUsageByModel = usageByModel(from: fetchedMinuteUsagePage.data)

        let selectedRateLimit = chooseDisplayRateLimit(
            from: fetchedRateLimits.data,
            dailyUsageByModel: dailyUsageByModel,
            minuteUsageByModel: minuteUsageByModel
        )

        let dailyUsage = dailyUsageByModel[selectedRateLimit.model] ?? .zero
        let minuteUsage = minuteUsageByModel[selectedRateLimit.model] ?? .zero

        let nextUTCDay = utcCalendar.date(byAdding: .day, value: 1, to: startOfDay)
        let nextUTCMinute = utcCalendar.date(byAdding: .minute, value: 1, to: startOfMinute)
        let projectSubtitle = "Project \(shortProjectID(projectID))"
        var windows: [QuotaWindow] = []
        let stats = analyticsStats(from: fetchedAnalyticsBuckets, now: now)
        let events = analyticsEvents(from: fetchedAnalyticsBuckets)

        if let dailyLimit = selectedRateLimit.maxRequestsPer1Day {
            windows.append(
                QuotaWindow(
                    label: "Requests / Day",
                    windowKind: .daily,
                    used: dailyUsage.requests,
                    total: dailyLimit,
                    resetDate: nextUTCDay,
                    unit: "req",
                    subtitle: "\(displayModelName(selectedRateLimit.model)) • \(projectSubtitle)"
                )
            )
        }

        windows.append(
            QuotaWindow(
                label: "Requests / Min",
                windowKind: .custom,
                used: minuteUsage.requests,
                total: selectedRateLimit.maxRequestsPer1Minute,
                resetDate: nextUTCMinute,
                unit: "req",
                subtitle: "\(displayModelName(selectedRateLimit.model)) • current UTC minute"
            )
        )

        windows.append(
            QuotaWindow(
                label: "Tokens / Min",
                windowKind: .custom,
                used: minuteUsage.tokens,
                total: selectedRateLimit.maxTokensPer1Minute,
                resetDate: nextUTCMinute,
                unit: "tok",
                subtitle: "\(displayModelName(selectedRateLimit.model)) • current UTC minute"
            )
        )

        let sortedEvents = events.sorted { $0.timestamp > $1.timestamp }
        let cappedEvents = Array(sortedEvents.prefix(1000))

        return QuotaSnapshot(
            providerID: .openaiAPI,
            displayName: "OpenAI API",
            planName: displayModelName(selectedRateLimit.model),
            windows: windows,
            stats: stats,
            events: cappedEvents,
            analyticsBuckets: fetchedAnalyticsBuckets,
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func fetchRateLimits(
        baseURL: URL,
        adminKey: String,
        projectID: String
    ) async throws -> OpenAIRateLimitListResponse {
        let requestURL = makeURL(
            baseURL: baseURL,
            pathComponents: ["organization", "projects", projectID, "rate_limits"],
            queryItems: [URLQueryItem(name: "limit", value: "100")]
        )
        let data = try await fetchData(from: requestURL, bearerToken: adminKey)

        do {
            return try decoder.decode(OpenAIRateLimitListResponse.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to decode OpenAI rate limits response.")
        }
    }

    private func fetchCompletionsUsage(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String,
        page: String? = nil
    ) async throws -> OpenAIUsageBucketPage {
        var queryItems = [
            URLQueryItem(name: "start_time", value: String(Int(startTime.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(endTime.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: bucketWidth),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "project_ids", value: projectID),
            URLQueryItem(name: "group_by", value: "model")
        ]
        if let page {
            queryItems.append(URLQueryItem(name: "page", value: page))
        }
        let requestURL = makeURL(
            baseURL: baseURL,
            pathComponents: ["organization", "usage", "completions"],
            queryItems: queryItems
        )
        let data = try await fetchData(from: requestURL, bearerToken: adminKey)

        do {
            return try decoder.decode(OpenAIUsageBucketPage.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to decode OpenAI completions usage response.")
        }
    }

    private func fetchAllCompletionsUsageBuckets(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String
    ) async throws -> [OpenAIUsageBucket] {
        var allBuckets: [OpenAIUsageBucket] = []
        var nextPage: String?

        repeat {
            let page = try await fetchCompletionsUsage(
                baseURL: baseURL,
                adminKey: adminKey,
                startTime: startTime,
                endTime: endTime,
                bucketWidth: bucketWidth,
                limit: limit,
                projectID: projectID,
                page: nextPage
            )
            allBuckets.append(contentsOf: page.data)
            nextPage = page.hasMore ? page.nextPage : nil
        } while nextPage != nil

        return allBuckets
    }

    private func fetchCosts(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String,
        page: String? = nil
    ) async throws -> OpenAICostBucketPage {
        var queryItems = [
            URLQueryItem(name: "start_time", value: String(Int(startTime.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(endTime.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: bucketWidth),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "project_ids", value: projectID)
        ]
        if let page {
            queryItems.append(URLQueryItem(name: "page", value: page))
        }

        let requestURL = makeURL(
            baseURL: baseURL,
            pathComponents: ["organization", "costs"],
            queryItems: queryItems
        )
        let data = try await fetchData(from: requestURL, bearerToken: adminKey)

        do {
            return try decoder.decode(OpenAICostBucketPage.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to decode OpenAI costs response.")
        }
    }

    private func fetchAllCostBuckets(
        baseURL: URL,
        adminKey: String,
        startTime: Date,
        endTime: Date,
        bucketWidth: String,
        limit: Int,
        projectID: String
    ) async throws -> [OpenAICostBucket] {
        var allBuckets: [OpenAICostBucket] = []
        var nextPage: String?

        repeat {
            let page = try await fetchCosts(
                baseURL: baseURL,
                adminKey: adminKey,
                startTime: startTime,
                endTime: endTime,
                bucketWidth: bucketWidth,
                limit: limit,
                projectID: projectID,
                page: nextPage
            )
            allBuckets.append(contentsOf: page.data)
            nextPage = page.hasMore ? page.nextPage : nil
        } while nextPage != nil

        return allBuckets
    }

    private func fetchAnalyticsBuckets(
        baseURL: URL,
        adminKey: String,
        projectID: String,
        startTime: Date,
        endTime: Date,
        now: Date
    ) async -> [UsageAnalyticsBucket] {
        async let usageResult: Result<[OpenAIUsageBucket], Error> = {
            do {
                let buckets = try await fetchAllCompletionsUsageBuckets(
                    baseURL: baseURL,
                    adminKey: adminKey,
                    startTime: startTime,
                    endTime: endTime,
                    bucketWidth: "1d",
                    limit: 30,
                    projectID: projectID
                )
                return .success(buckets)
            } catch {
                return .failure(error)
            }
        }()

        async let costResult: Result<[OpenAICostBucket], Error> = {
            do {
                let buckets = try await fetchAllCostBuckets(
                    baseURL: baseURL,
                    adminKey: adminKey,
                    startTime: startTime,
                    endTime: endTime,
                    bucketWidth: "1d",
                    limit: 30,
                    projectID: projectID
                )
                return .success(buckets)
            } catch {
                return .failure(error)
            }
        }()

        let (usageOutcome, costOutcome) = await (usageResult, costResult)

        let usageBuckets: [OpenAIUsageBucket]
        switch usageOutcome {
        case .success(let buckets):
            usageBuckets = buckets
        case .failure(let error):
            print("[OpenAIUsageProvider] Usage analytics fetch skipped: \(error.localizedDescription)")
            usageBuckets = []
        }

        let costBuckets: [OpenAICostBucket]
        switch costOutcome {
        case .success(let buckets):
            costBuckets = buckets
        case .failure(let error):
            print("[OpenAIUsageProvider] Cost analytics fetch skipped: \(error.localizedDescription)")
            costBuckets = []
        }

        return analyticsBuckets(
            usageBuckets: usageBuckets,
            costBuckets: costBuckets,
            fallbackProjectID: projectID,
            now: now
        )
    }

    private func fetchData(from url: URL, bearerToken: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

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

        switch httpResponse.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            throw ProviderFetchError.invalidCredential
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            let message = (try? decoder.decode(OpenAIErrorEnvelope.self, from: data).error.message)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw ProviderFetchError.parsingError(message)
        }
    }

    private func resolvedBaseURL(customEndpoint: String?) throws -> URL {
        let rawValue = customEndpoint ?? "https://api.openai.com/v1"
        guard var url = URL(string: rawValue) else {
            throw ProviderFetchError.parsingError("Custom OpenAI endpoint is not a valid URL.")
        }
        if url.path.isEmpty || url.path == "/" {
            url.appendPathComponent("v1")
        }
        return url
    }

    private func makeURL(
        baseURL: URL,
        pathComponents: [String],
        queryItems: [URLQueryItem]
    ) -> URL {
        var url = baseURL
        for component in pathComponents {
            url.appendPathComponent(component)
        }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems
        return components?.url ?? url
    }

    private func usageByModel(from buckets: [OpenAIUsageBucket]) -> [String: OpenAIUsageTotals] {
        var aggregated: [String: OpenAIUsageTotals] = [:]

        for bucket in buckets {
            for result in bucket.results {
                let model = result.model ?? "All models"
                var current = aggregated[model] ?? .zero
                current.requests += result.numModelRequests
                current.tokens += result.totalTokens
                aggregated[model] = current
            }
        }

        return aggregated
    }

    private func analyticsBuckets(
        usageBuckets: [OpenAIUsageBucket],
        costBuckets: [OpenAICostBucket],
        fallbackProjectID: String,
        now: Date
    ) -> [UsageAnalyticsBucket] {
        var buckets: [UsageAnalyticsBucket] = []

        for bucket in usageBuckets {
            let startDate = Date(timeIntervalSince1970: bucket.startTime)
            let endDate = Date(timeIntervalSince1970: bucket.endTime)

            for result in bucket.results {
                let model = normalizedModelName(result.model)
                let projectID = result.projectID ?? fallbackProjectID
                let cachedTokens = result.inputCachedTokens ?? 0
                let uncachedInput = max(0, result.inputTokens - cachedTokens)
                let analyticsBucket = UsageAnalyticsBucket(
                    startDate: startDate,
                    endDate: endDate,
                    model: model,
                    projectID: projectID,
                    inputTokens: uncachedInput,
                    outputTokens: result.outputTokens + (result.outputAudioTokens ?? 0),
                    cachedInputTokens: cachedTokens + (result.inputAudioTokens ?? 0),
                    requests: result.numModelRequests,
                    costUSD: nil,
                    source: .officialAPI
                )
                if analyticsBucket.hasUsage {
                    buckets.append(analyticsBucket)
                }
            }
        }

        for bucket in costBuckets {
            let startDate = Date(timeIntervalSince1970: bucket.startTime)
            let endDate = Date(timeIntervalSince1970: bucket.endTime)
            let totalCost = bucket.results.reduce(0.0) { $0 + $1.amount.value }
            guard totalCost > 0 else { continue }

            buckets.append(
                UsageAnalyticsBucket(
                    startDate: startDate,
                    endDate: endDate,
                    model: nil,
                    projectID: fallbackProjectID,
                    costUSD: totalCost,
                    source: .officialAPI,
                    note: "Cost"
                )
            )
        }

        return buckets
            .filter { $0.startDate <= now }
            .sorted {
                if $0.startDate == $1.startDate {
                    return ($0.model ?? $0.note ?? "") < ($1.model ?? $1.note ?? "")
                }
                return $0.startDate > $1.startDate
            }
    }

    private func analyticsStats(from buckets: [UsageAnalyticsBucket], now: Date) -> [QuotaStat] {
        guard !buckets.isEmpty else { return [] }

        let dayStart = utcCalendar.startOfDay(for: now)
        let sevenDayStart = utcCalendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let thirtyDayStart = utcCalendar.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart

        let today = analyticsTotals(from: buckets, since: dayStart)
        let sevenDay = analyticsTotals(from: buckets, since: sevenDayStart)
        let thirtyDay = analyticsTotals(from: buckets, since: thirtyDayStart)

        var stats: [QuotaStat] = [
            QuotaStat(label: "Today Tokens", value: today.tokens, unit: "tok", subtitle: "Official usage API"),
            QuotaStat(label: "7D Tokens", value: sevenDay.tokens, unit: "tok", subtitle: "Official usage API"),
            QuotaStat(label: "30D Tokens", value: thirtyDay.tokens, unit: "tok", subtitle: "Official usage API"),
            QuotaStat(label: "Today Requests", value: today.requests, unit: "req", subtitle: "Official usage API"),
            QuotaStat(label: "7D Requests", value: sevenDay.requests, unit: "req", subtitle: "Official usage API")
        ]

        if thirtyDay.cost > 0 {
            stats.append(QuotaStat(label: "Today Cost", value: today.cost, unit: "$", subtitle: "Official costs API"))
            stats.append(QuotaStat(label: "7D Cost", value: sevenDay.cost, unit: "$", subtitle: "Official costs API"))
            stats.append(QuotaStat(label: "30D Cost", value: thirtyDay.cost, unit: "$", subtitle: "Official costs API"))
        }

        return stats
    }

    private func analyticsEvents(from buckets: [UsageAnalyticsBucket]) -> [UsageEvent] {
        let grouped = Dictionary(grouping: buckets.filter { $0.totalTokens > 0 }, by: { $0.startDate })

        return grouped.map { date, dayBuckets in
            let tokens = dayBuckets.reduce(0) { $0 + $1.totalTokens }
            let model = topModelName(in: dayBuckets)
            return UsageEvent(timestamp: date, tokens: tokens, model: model, type: .bucket)
        }
        .sorted { $0.timestamp > $1.timestamp }
        .prefix(1_000)
        .map { $0 }
    }

    private func analyticsTotals(from buckets: [UsageAnalyticsBucket], since startDate: Date) -> OpenAIAnalyticsTotals {
        var totals = OpenAIAnalyticsTotals()
        for bucket in buckets where bucket.startDate >= startDate {
            totals.tokens += bucket.totalTokens
            totals.requests += bucket.requests
            totals.cost += bucket.costUSD ?? 0
        }
        return totals
    }

    private func topModelName(in buckets: [UsageAnalyticsBucket]) -> String? {
        let totalsByModel = buckets.reduce(into: [String: Double]()) { partial, bucket in
            guard let model = bucket.model else { return }
            partial[model, default: 0] += bucket.totalTokens
        }
        return totalsByModel.max { lhs, rhs in
            if lhs.value == rhs.value { return lhs.key > rhs.key }
            return lhs.value < rhs.value
        }?.key
    }

    private func chooseDisplayRateLimit(
        from rateLimits: [OpenAIRateLimit],
        dailyUsageByModel: [String: OpenAIUsageTotals],
        minuteUsageByModel: [String: OpenAIUsageTotals]
    ) -> OpenAIRateLimit {
        rateLimits.max { lhs, rhs in
            let leftScore = utilizationScore(
                for: lhs,
                dailyUsage: dailyUsageByModel[lhs.model] ?? .zero,
                minuteUsage: minuteUsageByModel[lhs.model] ?? .zero
            )
            let rightScore = utilizationScore(
                for: rhs,
                dailyUsage: dailyUsageByModel[rhs.model] ?? .zero,
                minuteUsage: minuteUsageByModel[rhs.model] ?? .zero
            )

            if leftScore == rightScore {
                let leftActivity = activityScore(
                    dailyUsage: dailyUsageByModel[lhs.model] ?? .zero,
                    minuteUsage: minuteUsageByModel[lhs.model] ?? .zero
                )
                let rightActivity = activityScore(
                    dailyUsage: dailyUsageByModel[rhs.model] ?? .zero,
                    minuteUsage: minuteUsageByModel[rhs.model] ?? .zero
                )

                if leftActivity == rightActivity {
                    return lhs.model < rhs.model
                }

                return leftActivity < rightActivity
            }

            return leftScore < rightScore
        } ?? rateLimits[0]
    }

    private func utilizationScore(
        for rateLimit: OpenAIRateLimit,
        dailyUsage: OpenAIUsageTotals,
        minuteUsage: OpenAIUsageTotals
    ) -> Double {
        var score = 0.0

        if let dailyLimit = rateLimit.maxRequestsPer1Day, dailyLimit > 0 {
            score = max(score, dailyUsage.requests / dailyLimit)
        }

        if rateLimit.maxRequestsPer1Minute > 0 {
            score = max(score, minuteUsage.requests / rateLimit.maxRequestsPer1Minute)
        }

        if rateLimit.maxTokensPer1Minute > 0 {
            score = max(score, minuteUsage.tokens / rateLimit.maxTokensPer1Minute)
        }

        return score
    }

    private func activityScore(
        dailyUsage: OpenAIUsageTotals,
        minuteUsage: OpenAIUsageTotals
    ) -> Double {
        (dailyUsage.requests * 10_000) + (minuteUsage.requests * 100) + minuteUsage.tokens
    }

    private func displayModelName(_ model: String) -> String {
        model
    }

    private func normalizedModelName(_ model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty else {
            return nil
        }
        return model
    }

    private func shortProjectID(_ projectID: String) -> String {
        guard projectID.count > 18 else { return projectID }
        return "\(projectID.prefix(10))…\(projectID.suffix(4))"
    }
}

private struct OpenAIErrorEnvelope: Decodable {
    let error: OpenAIErrorDetail
}

private struct OpenAIErrorDetail: Decodable {
    let message: String
}

private struct OpenAIUsageBucketPage: Decodable {
    let object: String
    let data: [OpenAIUsageBucket]
    let hasMore: Bool
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case hasMore = "has_more"
        case nextPage = "next_page"
    }
}

private struct OpenAIUsageBucket: Decodable {
    let object: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let results: [OpenAICompletionsUsageResult]

    private enum CodingKeys: String, CodingKey {
        case object
        case startTime = "start_time"
        case endTime = "end_time"
        case results
    }
}

private struct OpenAICompletionsUsageResult: Decodable {
    let inputTokens: Double
    let outputTokens: Double
    let inputCachedTokens: Double?
    let inputAudioTokens: Double?
    let outputAudioTokens: Double?
    let numModelRequests: Double
    let model: String?
    let projectID: String?

    var totalTokens: Double {
        inputTokens + outputTokens + (inputAudioTokens ?? 0) + (outputAudioTokens ?? 0)
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case inputCachedTokens = "input_cached_tokens"
        case inputAudioTokens = "input_audio_tokens"
        case outputAudioTokens = "output_audio_tokens"
        case numModelRequests = "num_model_requests"
        case model
        case projectID = "project_id"
    }
}

private struct OpenAIRateLimitListResponse: Decodable {
    let object: String
    let data: [OpenAIRateLimit]
    let firstID: String?
    let lastID: String?
    let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case firstID = "first_id"
        case lastID = "last_id"
        case hasMore = "has_more"
    }
}

private struct OpenAIRateLimit: Decodable {
    let id: String
    let model: String
    let maxRequestsPer1Minute: Double
    let maxTokensPer1Minute: Double
    let maxRequestsPer1Day: Double?
    let maxImagesPer1Minute: Double?
    let maxAudioMegabytesPer1Minute: Double?
    let batch1DayMaxInputTokens: Double?

    private enum CodingKeys: String, CodingKey {
        case id
        case model
        case maxRequestsPer1Minute = "max_requests_per_1_minute"
        case maxTokensPer1Minute = "max_tokens_per_1_minute"
        case maxRequestsPer1Day = "max_requests_per_1_day"
        case maxImagesPer1Minute = "max_images_per_1_minute"
        case maxAudioMegabytesPer1Minute = "max_audio_megabytes_per_1_minute"
        case batch1DayMaxInputTokens = "batch_1_day_max_input_tokens"
    }
}

private struct OpenAIUsageTotals {
    var requests: Double
    var tokens: Double

    static let zero = OpenAIUsageTotals(requests: 0, tokens: 0)
}

private struct OpenAIAnalyticsTotals {
    var tokens: Double = 0
    var requests: Double = 0
    var cost: Double = 0
}

private struct OpenAICostBucketPage: Decodable {
    let object: String?
    let data: [OpenAICostBucket]
    let hasMore: Bool
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case hasMore = "has_more"
        case nextPage = "next_page"
    }
}

private struct OpenAICostBucket: Decodable {
    let object: String?
    let startTime: TimeInterval
    let endTime: TimeInterval
    let results: [OpenAICostResult]

    private enum CodingKeys: String, CodingKey {
        case object
        case startTime = "start_time"
        case endTime = "end_time"
        case results
    }
}

private struct OpenAICostResult: Decodable {
    let amount: OpenAIMoneyAmount
    let projectID: String?
    let lineItem: String?

    private enum CodingKeys: String, CodingKey {
        case amount
        case projectID = "project_id"
        case lineItem = "line_item"
    }
}

private struct OpenAIMoneyAmount: Decodable {
    let value: Double
    let currency: String?
}

// MARK: - Unified Credential Import Service

/// Unified credential import service for all providers.
/// Supports auto-detection of known credential files and manual file import.
public enum CredentialImportService {

    public struct ImportedCredential {
        public let accessToken: String?
        public let accountIdentifier: String?
        public let customEndpoint: String?
        public let extraFields: [String: String]?
        /// Security-scoped bookmark data for accessing files outside sandbox
        public let bookmarkData: Data?

        public init(accessToken: String?, accountIdentifier: String?, customEndpoint: String? = nil, extraFields: [String: String]? = nil, bookmarkData: Data? = nil) {
            self.accessToken = accessToken
            self.accountIdentifier = accountIdentifier
            self.customEndpoint = customEndpoint
            self.extraFields = extraFields
            self.bookmarkData = bookmarkData
        }
    }

    public enum ImportError: LocalizedError {
        case userCancelled
        case fileNotFound
        case fileUnreadable
        case invalidFormat
        case unsupportedProvider
        case missingRequiredField(String)

        public var errorDescription: String? {
            switch self {
            case .userCancelled:
                return "Import cancelled."
            case .fileNotFound:
                return "File not found."
            case .fileUnreadable:
                return "Could not read file. Check permissions."
            case .invalidFormat:
                return "Invalid file format."
            case .unsupportedProvider:
                return "Unsupported provider format."
            case .missingRequiredField(let field):
                return "Missing required field: \(field)"
            }
        }
    }

    // MARK: - Known Credential Locations

    public struct DetectedCredential: Identifiable {
        public let id = UUID()
        public let providerID: ProviderID
        public let fileURL: URL
        public let description: String
    }

    /// Auto-detect known credential files
    public static func detectAvailableCredentials() -> [DetectedCredential] {
        var detected: [DetectedCredential] = []

        guard let home = detectedHomeDirectory() else {
            return detected
        }

        // Codex: ~/.codex/auth.json
        let codexPath = home.appendingPathComponent(".codex/auth.json")
        if FileManager.default.fileExists(atPath: codexPath.path) {
            detected.append(DetectedCredential(
                providerID: .openai,
                fileURL: codexPath,
                description: "Codex CLI session"
            ))
        }

        // Codex telemetry: ~/.codex
        let codexRoot = home.appendingPathComponent(".codex")
        let codexLogRoot = codexRoot.appendingPathComponent("log")
        let codexSQLite = codexRoot.appendingPathComponent("logs_2.sqlite")
        let codexSessionIndex = codexRoot.appendingPathComponent("session_index.jsonl")
        if FileManager.default.fileExists(atPath: codexLogRoot.path)
            || FileManager.default.fileExists(atPath: codexSQLite.path)
            || FileManager.default.fileExists(atPath: codexSessionIndex.path) {
            detected.append(DetectedCredential(
                providerID: .codexTelemetry,
                fileURL: codexRoot,
                description: "Codex telemetry logs"
            ))
        }

        // ChatGPT desktop app cache: ~/Library/Application Support/com.openai.chat
        let chatGPTRoot = home.appendingPathComponent("Library/Application Support/com.openai.chat")
        if FileManager.default.fileExists(atPath: chatGPTRoot.path) {
            detected.append(DetectedCredential(
                providerID: .chatgpt,
                fileURL: chatGPTRoot,
                description: "ChatGPT desktop cache"
            ))
        }

        // Claude: Check for any session export
        let claudeRoot = home.appendingPathComponent(".claude")
        let claudeProjects = claudeRoot.appendingPathComponent("projects")
        if FileManager.default.fileExists(atPath: claudeRoot.path)
            || FileManager.default.fileExists(atPath: claudeProjects.path) {
            detected.append(DetectedCredential(
                providerID: .claude,
                fileURL: claudeRoot,
                description: "Claude Code local logs"
            ))
        }

        // Cursor: Check for state.vscdb which contains local editor auth state.
        // This is useful for discovery, but not sufficient for dashboard usage.
        let cursorStateDBPath = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        if FileManager.default.fileExists(atPath: cursorStateDBPath.path) {
            detected.append(DetectedCredential(
                providerID: .cursor,
                fileURL: cursorStateDBPath,
                description: "Cursor local state"
            ))
        }

        // Devin: Check for state.vscdb which contains cached quota and auth state
        let devinStateDBPath = home.appendingPathComponent("Library/Application Support/Devin/User/globalStorage/state.vscdb")
        if FileManager.default.fileExists(atPath: devinStateDBPath.path) {
            detected.append(DetectedCredential(
                providerID: .devin,
                fileURL: devinStateDBPath,
                description: "Devin local state"
            ))
        }

        // Gemini: ~/.gemini
        let geminiRoot = home.appendingPathComponent(".gemini")
        if FileManager.default.fileExists(atPath: geminiRoot.path) {
            detected.append(DetectedCredential(
                providerID: .gemini,
                fileURL: geminiRoot,
                description: "Gemini CLI local session"
            ))
        }

        // Kimi Code 0.26+ migrated from ~/.kimi to ~/.kimi-code.
        let kimiRoots = [".kimi-code", ".kimi"]
        let detectedKimiRoot = kimiRoots
            .map { home.appendingPathComponent($0, isDirectory: true) }
            .first(where: {
                FileManager.default.fileExists(atPath: KimiCodeSignIn.locate(from: $0).fileURL.path)
            })
        if let kimiRoot = detectedKimiRoot {
            detected.append(DetectedCredential(
                providerID: .kimi,
                fileURL: kimiRoot,
                description: "Kimi Code CLI session"
            ))
        }

        // Grok CLI: ~/.grok/bin/grok
        let grokRoot = home.appendingPathComponent(".grok")
        if grokRootContainsExecutable(grokRoot) {
            detected.append(DetectedCredential(
                providerID: .grok,
                fileURL: grokRoot,
                description: "Grok CLI data folder"
            ))
        }

        let antigravityRoot = home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-cli", isDirectory: true)
        // CLI 1.5 keeps the default profile's sign-in in the Keychain, so the
        // folder itself is enough here.
        if FileManager.default.fileExists(atPath: antigravityRoot.path),
           AntigravityCLISignIn.folderProvidesSignIn(antigravityRoot, homeDirectory: home.path) {
            detected.append(DetectedCredential(
                providerID: .antigravity,
                fileURL: antigravityRoot,
                description: "Antigravity CLI session"
            ))
        }

        let mistralRoot = home.appendingPathComponent(".vibe", isDirectory: true)
        if FileManager.default.fileExists(
            atPath: mistralRoot.appendingPathComponent("logs/session", isDirectory: true).path
        ) {
            detected.append(DetectedCredential(
                providerID: .mistral,
                fileURL: mistralRoot,
                description: "Mistral Vibe usage estimates"
            ))
        }

        let museRoot = home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("muse", isDirectory: true)
        if FileManager.default.fileExists(
            atPath: museRoot.appendingPathComponent("sessions", isDirectory: true).path
        ) {
            detected.append(DetectedCredential(
                providerID: .meta,
                fileURL: museRoot,
                description: "Meta Muse session usage"
            ))
        }

        return detected
    }

    // MARK: - Import from URL

    /// Import credentials from a user-selected file URL
    public static func importFromURL(_ url: URL, for providerID: ProviderID) throws -> ImportedCredential {
        guard url.isFileURL else { throw ImportError.fileNotFound }
        let selectedIsDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory)
            ?? url.hasDirectoryPath

        if providerID == .codexTelemetry {
            let selectedURL = url
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: selectedURL.path,
                extraFields: [
                    "codexTelemetrySource": url.hasDirectoryPath ? "directory" : "file"
                ],
                bookmarkData: makeSecurityScopedBookmarkData(for: selectedURL)
            )
        }

        if providerID == .openai, selectedIsDirectory {
            let authURL = url.appendingPathComponent("auth.json")
            guard let data = try? Data(contentsOf: authURL, options: [.mappedIfSafe]),
                  data.count <= 2 * 1024 * 1024,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = CodexSessionCredentialParser.parse(json) else {
                throw ImportError.missingRequiredField("auth.json with access_token")
            }

            return ImportedCredential(
                accessToken: values.accessToken,
                accountIdentifier: values.accountIdentifier,
                customEndpoint: url.path,
                extraFields: ["codexAuthSource": "directory"],
                bookmarkData: makeSecurityScopedBookmarkData(for: url)
            )
        }

        if providerID == .chatgpt {
            let resolvedRoot = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: resolvedRoot.path,
                extraFields: [
                    "chatgptLocalSource": url.hasDirectoryPath ? "directory" : "file"
                ],
                bookmarkData: makeSecurityScopedBookmarkData(for: resolvedRoot)
            )
        }

        if (providerID == .cursor || providerID == .x), url.hasDirectoryPath {
            let stateDBURL = url.appendingPathComponent("state.vscdb")
            let backupDBURL = url.appendingPathComponent("state.vscdb.backup")
            guard FileManager.default.fileExists(atPath: stateDBURL.path)
                    || FileManager.default.fileExists(atPath: backupDBURL.path) else {
                throw ImportError.missingRequiredField("state.vscdb")
            }

            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: stateDBURL.path,
                extraFields: [
                    "cursorAuthMode": "localState",
                    "cursorLocalStateSource": "directory"
                ],
                bookmarkData: makeSecurityScopedBookmarkData(for: url)
            )
        }

        // Special handling for SQLite databases (Devin and Cursor)
        if url.lastPathComponent == "state.vscdb" {
            print("[CredentialImportService] Reading SQLite database immediately: \(url.path)")

            // For Cursor: capture the selected DB path with a security-scoped
            // bookmark. The local editor token is useful for cached metadata,
            // but it is not enough for cursor.com live usage on its own.
            if providerID == .cursor || providerID == .x {
                let bookmarkData = makeSecurityScopedBookmarkData(for: url)
                return ImportedCredential(
                    accessToken: nil,
                    accountIdentifier: nil,
                    customEndpoint: url.path,
                    extraFields: [
                        "cursorAuthMode": "localState",
                        "cursorLocalStateSource": "file"
                    ],
                    bookmarkData: bookmarkData
                )
            }

            if providerID == .devin {
                // Bookmark the FILE itself, not the parent directory.
                // NSOpenPanel grants security-scoped access only to the user-selected URL;
                // bookmarking the parent directory produces an invalid bookmark that fails
                // to resolve on the next launch, forcing the user to re-import every time.
                let bookmarkData = makeSecurityScopedBookmarkData(for: url)
                let authStatus = readDevinAuthStatus(from: url)

                return ImportedCredential(
                    accessToken: authStatus?.apiKey,
                    accountIdentifier: authStatus?.accountIdentifier,
                    customEndpoint: url.path,
                    extraFields: authStatus?.extraFields,
                    bookmarkData: bookmarkData
                )
            }

            // For other providers, store the file path for future local reads.
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: url.path,
                extraFields: nil,
                bookmarkData: nil
            )
        }

        if providerID == .claude || providerID == .gemini {
            let selectedRoot = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
            let bookmarkData = makeSecurityScopedBookmarkData(for: selectedRoot)

            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: selectedRoot.path,
                extraFields: nil,
                bookmarkData: bookmarkData
            )
        }

        if providerID == .kimi, url.hasDirectoryPath {
            // The folder, not this file, is what later fetches follow, so a
            // CLI that signs in to another Kimi deployment is picked up.
            let signIn = KimiCodeSignIn.locate(from: url)
            guard FileManager.default.fileExists(atPath: signIn.fileURL.path) else {
                throw ImportError.missingRequiredField("credentials/\(signIn.environment.credentialFileName)")
            }

            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: signIn.fileURL.path,
                extraFields: [
                    "kimiAuthMode": "oauthFile",
                    "kimiCredentialSource": "directory"
                ],
                bookmarkData: makeSecurityScopedReadWriteBookmarkData(for: url)
            )
        }

        if providerID == .grok {
            let selectedRoot = grokRootURL(fromSelectedURL: url)
            guard grokRootContainsExecutable(selectedRoot) else {
                throw ImportError.missingRequiredField("bin/grok")
            }

            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: selectedRoot.path,
                extraFields: [
                    "grokSource": "directory"
                ],
                bookmarkData: makeSecurityScopedReadWriteBookmarkData(for: selectedRoot)
            )
        }

        if providerID == .antigravity {
            let rootURL = antigravityRootURL(fromSelectedURL: url)
            // The default folder's sign-in is in the Keychain (CLI 1.5+).
            guard AntigravityCLISignIn.folderProvidesSignIn(
                rootURL,
                homeDirectory: ClaudeConfigDirKeychain.realHomeDirectory()
            ) else {
                throw ImportError.missingRequiredField(AntigravityCLISignIn.tokenFileName)
            }
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: rootURL.path,
                extraFields: ["antigravitySource": "officialCLIData"],
                bookmarkData: makeSecurityScopedBookmarkData(for: rootURL)
            )
        }

        if providerID == .mistral, selectedIsDirectory {
            let sessionsURL: URL
            switch url.lastPathComponent {
            case "session":
                sessionsURL = url
            case "logs":
                sessionsURL = url.appendingPathComponent("session", isDirectory: true)
            default:
                sessionsURL = url.appendingPathComponent("logs/session", isDirectory: true)
            }
            guard FileManager.default.fileExists(atPath: sessionsURL.path) else {
                throw ImportError.missingRequiredField("logs/session")
            }
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: url.path,
                extraFields: ["mistralSource": "vibeMetadata"],
                bookmarkData: makeSecurityScopedBookmarkData(for: url)
            )
        }

        if providerID == .meta, selectedIsDirectory {
            let museRoot: URL
            switch url.lastPathComponent {
            case "sessions":
                museRoot = url.deletingLastPathComponent()
            case "muse":
                museRoot = url
            default:
                museRoot = url
            }
            let sessionsURL = url.lastPathComponent == "sessions"
                ? url
                : museRoot.appendingPathComponent("sessions", isDirectory: true)
            guard FileManager.default.fileExists(atPath: sessionsURL.path) else {
                throw ImportError.missingRequiredField("sessions")
            }
            // Bookmark the Powerbox-selected URL (often `sessions`), not only the parent
            // muse root — sandbox grants apply to the selection. customEndpoint stays
            // museRoot.path for display / normalized data-home resolution.
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: museRoot.path,
                extraFields: ["metaSource": "museDataHome"],
                bookmarkData: makeSecurityScopedBookmarkData(for: url)
            )
        }

        if providerID == .cerebras {
            let isCSV = url.pathExtension.lowercased() == "csv"
            let hasCSV = selectedIsDirectory && ((try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ))?.contains(where: { $0.pathExtension.lowercased() == "csv" }) == true)
            guard isCSV || hasCSV else {
                throw ImportError.missingRequiredField("Cerebras Analytics CSV")
            }
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: url.path,
                extraFields: ["cerebrasSource": isCSV ? "analyticsCSV" : "analyticsFolder"],
                bookmarkData: makeSecurityScopedBookmarkData(for: url)
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ImportError.fileUnreadable
        }

        // Try to parse as JSON first
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return try parseJSON(json, for: providerID, sourceURL: url)
        }

        // Try to parse as plain text (single token)
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if !text.isEmpty && !text.contains("{") {
                // Single line token
                return ImportedCredential(
                    accessToken: text,
                    accountIdentifier: nil,
                    customEndpoint: nil,
                    extraFields: nil,
                    bookmarkData: nil
                )
            }
        }

        throw ImportError.invalidFormat
    }

    // MARK: - SQLite Helpers

    private struct DevinAuthState {
        let apiKey: String?
        let accountIdentifier: String?
        let extraFields: [String: String]?
    }

    private static func readDevinAuthStatus(from url: URL) -> DevinAuthState? {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            print("[CredentialImportService] Devin state.vscdb not readable at path: \(url.path)")
            return nil
        }

        guard let db = openSQLiteSnapshotDatabase(at: url) else {
            print("[CredentialImportService] Failed to open Devin state.vscdb")
            return nil
        }
        defer { sqlite3_close(db) }

        guard let rawValue = readSQLiteValue(
            from: db,
            query: """
            SELECT value FROM ItemTable 
            WHERE key IN ('devinAuthStatus', 'windsurfAuthStatus', 'codeiumAuthStatus', 'authStatus')
            OR key LIKE '%AuthStatus%'
            ORDER BY CASE 
                WHEN key LIKE 'devin%' THEN 1 
                WHEN key LIKE 'windsurf%' THEN 2 
                WHEN key LIKE 'codeium%' THEN 3 
                ELSE 4 
            END 
            LIMIT 1;
            """
        ),
        let data = rawValue.data(using: .utf8),
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            print("[CredentialImportService] No Devin auth status found in database")
            return nil
        }

        let apiKey = json["apiKey"] as? String
            ?? json["api_key"] as? String
            ?? json["access_token"] as? String
        let accountIdentifier = inferredDevinAccountIdentifier(from: json)

        var extraFields: [String: String] = [:]
        if let userStatus = json["userStatusProtoBinaryBase64"] as? String, !userStatus.isEmpty {
            extraFields["devinUserStatusProtoBinaryBase64"] = userStatus
        }

        return DevinAuthState(
            apiKey: apiKey,
            accountIdentifier: accountIdentifier,
            extraFields: extraFields.isEmpty ? nil : extraFields
        )
    }

    private static func inferredDevinAccountIdentifier(from json: [String: Any]) -> String? {
        guard let encoded = json["userStatusProtoBinaryBase64"] as? String,
              let data = Data(base64Encoded: encoded),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }

        let uuidPattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        guard let regex = try? NSRegularExpression(pattern: uuidPattern) else {
            return nil
        }

        let range = NSRange(decoded.startIndex..., in: decoded)
        guard let match = regex.firstMatch(in: decoded, options: [], range: range),
              let foundRange = Range(match.range, in: decoded) else {
            return nil
        }

        return String(decoded[foundRange])
    }

    private static func readSQLiteValue(from db: OpaquePointer, query: String) -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW,
              let textPointer = sqlite3_column_text(statement, 0) else {
            return nil
        }

        return String(cString: textPointer)
    }

    private static func openSQLiteSnapshotDatabase(at url: URL) -> OpaquePointer? {
        let candidates = sqliteSnapshotCandidates(for: url)

        for candidate in candidates {
            guard FileManager.default.isReadableFile(atPath: candidate.path) else { continue }

            var db: OpaquePointer?
            let uri = candidate.absoluteString + "?mode=ro&immutable=1"
            if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db {
                return db
            }

            if let db {
                sqlite3_close(db)
            }
        }

        return nil
    }

    private static func sqliteSnapshotCandidates(for url: URL) -> [URL] {
        guard url.lastPathComponent == "state.vscdb" else {
            return [url]
        }

        return [
            url,
            url.deletingLastPathComponent().appendingPathComponent("state.vscdb.backup")
        ]
    }

    // MARK: - Provider-Specific Parsers

    private static func parseJSON(_ json: [String: Any], for providerID: ProviderID, sourceURL: URL) throws -> ImportedCredential {
        switch providerID {
        case .openai:
            return try parseCodexJSON(json, sourceURL: sourceURL)
        case .openaiAPI:
            return try parseOpenAIAPIJSON(json)
        case .chatgpt:
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: sourceURL.hasDirectoryPath ? sourceURL.path : sourceURL.deletingLastPathComponent().path,
                extraFields: [
                    "chatgptLocalSource": "json"
                ],
                bookmarkData: makeSecurityScopedBookmarkData(for: sourceURL.hasDirectoryPath ? sourceURL : sourceURL.deletingLastPathComponent())
            )
        case .codexTelemetry:
            let selectedURL = sourceURL
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: selectedURL.path,
                extraFields: [
                    "codexTelemetrySource": "json"
                ],
                bookmarkData: makeSecurityScopedBookmarkData(for: selectedURL)
            )
        case .claude:
            return try parseClaudeJSON(json, sourceURL: sourceURL)
        case .cursor, .x:
            return try parseCursorJSON(json)
        case .devin:
            return try parseDevinJSON(json, sourceURL: sourceURL)
        case .gemini:
            let selectedRoot = sourceURL.hasDirectoryPath ? sourceURL : sourceURL.deletingLastPathComponent()
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: selectedRoot.path,
                extraFields: nil,
                bookmarkData: makeSecurityScopedBookmarkData(for: selectedRoot)
            )
        case .kimi:
            return try parseKimiJSON(json, sourceURL: sourceURL)
        case .mistral:
            guard let token = json["admin_api_key"] as? String
                ?? json["api_key"] as? String
                ?? json["access_token"] as? String else {
                throw ImportError.missingRequiredField("admin_api_key")
            }
            return ImportedCredential(
                accessToken: token,
                accountIdentifier: nil,
                extraFields: ["mistralSource": "adminAPI"]
            )
        case .deepseek:
            guard let token = json["api_key"] as? String
                ?? json["access_token"] as? String
                ?? json["token"] as? String else {
                throw ImportError.missingRequiredField("api_key")
            }
            return ImportedCredential(accessToken: token, accountIdentifier: nil)
        case .grok, .antigravity, .cerebras, .meta, .ollama, .openrouter, .qwen, .mimo, .minimax, .heatmap:
            throw ImportError.unsupportedProvider
        }
    }

    private static func parseCodexJSON(
        _ json: [String: Any],
        sourceURL: URL
    ) throws -> ImportedCredential {
        guard let values = CodexSessionCredentialParser.parse(json) else {
            throw ImportError.missingRequiredField("tokens or access_token")
        }

        return ImportedCredential(
            accessToken: values.accessToken,
            accountIdentifier: values.accountIdentifier,
            customEndpoint: sourceURL.path,
            extraFields: ["codexAuthSource": "file"],
            bookmarkData: makeSecurityScopedBookmarkData(for: sourceURL)
        )
    }

    private static func parseOpenAIAPIJSON(_ json: [String: Any]) throws -> ImportedCredential {
        let accessToken = json["admin_api_key"] as? String
            ?? json["api_key"] as? String
            ?? json["apiKey"] as? String
            ?? json["access_token"] as? String
            ?? json["token"] as? String

        guard let token = accessToken else {
            throw ImportError.missingRequiredField("admin_api_key or api_key")
        }

        let projectID = json["project_id"] as? String
            ?? json["projectID"] as? String
            ?? json["project"] as? String

        return ImportedCredential(
            accessToken: token,
            accountIdentifier: projectID,
            customEndpoint: nil,
            extraFields: nil,
            bookmarkData: nil
        )
    }

    private static func parseClaudeJSON(_ json: [String: Any], sourceURL: URL) throws -> ImportedCredential {
        // Claude might export in various formats
        // Try common field names
        let accessToken = json["api_key"] as? String
            ?? json["session_token"] as? String
            ?? json["access_token"] as? String
            ?? json["token"] as? String

        guard let token = accessToken else {
            throw ImportError.missingRequiredField("api_key or session_token")
        }

        return ImportedCredential(
            accessToken: token,
            accountIdentifier: json["workspace_id"] as? String ?? json["account_id"] as? String,
            customEndpoint: nil,
            extraFields: nil,
            bookmarkData: nil
        )
    }

    private static func parseCursorJSON(_ json: [String: Any]) throws -> ImportedCredential {
        let accessToken = json["accessToken"] as? String
            ?? json["access_token"] as? String
            ?? json["token"] as? String
            ?? json["api_key"] as? String

        guard let token = accessToken else {
            throw ImportError.missingRequiredField("accessToken or token")
        }

        return ImportedCredential(
            accessToken: token,
            accountIdentifier: json["team_id"] as? String ?? json["user_id"] as? String,
            customEndpoint: nil,
            extraFields: [
                "cursorAuthMode": "bearer"
            ],
            bookmarkData: nil
        )
    }

    private static func parseDevinJSON(_ json: [String: Any], sourceURL: URL) throws -> ImportedCredential {
        // If the selected file is state.vscdb, store its path as customEndpoint
        // so the provider can read quota data directly from it
        if sourceURL.lastPathComponent == "state.vscdb" {
            print("[CredentialImportService] Creating bookmark in parseDevinJSON for: \(sourceURL.path)")
            let bookmarkData = makeSecurityScopedBookmarkData(for: sourceURL)
            if let bookmarkData {
                print("[CredentialImportService] Created bookmark in parseDevinJSON (length: \(bookmarkData.count))")
            }
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: sourceURL.path,
                extraFields: nil,
                bookmarkData: bookmarkData
            )
        }

        let accessToken = json["api_key"] as? String
            ?? json["token"] as? String
            ?? json["access_token"] as? String

        guard let token = accessToken else {
            throw ImportError.missingRequiredField("api_key or token")
        }

        return ImportedCredential(
            accessToken: token,
            accountIdentifier: json["team_id"] as? String,
            customEndpoint: nil,
            extraFields: nil,
            bookmarkData: nil
        )
    }

    private static func parseKimiJSON(_ json: [String: Any], sourceURL: URL) throws -> ImportedCredential {
        if json["refresh_token"] is String || json["expires_at"] != nil || json["scope"] as? String == "kimi-code" {
            guard sourceURL.isFileURL else { throw ImportError.fileNotFound }
            return ImportedCredential(
                accessToken: nil,
                accountIdentifier: nil,
                customEndpoint: sourceURL.path,
                extraFields: [
                    "kimiAuthMode": "oauthFile"
                ],
                bookmarkData: makeSecurityScopedReadWriteBookmarkData(for: sourceURL)
            )
        }

        let accessToken = json["api_key"] as? String
            ?? json["apiKey"] as? String
            ?? json["token"] as? String
            ?? json["access_token"] as? String

        guard let token = accessToken else {
            throw ImportError.missingRequiredField("api_key or access_token")
        }

        return ImportedCredential(
            accessToken: token,
            accountIdentifier: nil,
            customEndpoint: nil,
            extraFields: [
                "kimiAuthMode": "apiKey"
            ],
            bookmarkData: nil
        )
    }

    private static func detectedHomeDirectory() -> URL? {
        #if os(macOS)
        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        return URL(fileURLWithPath: realHomePath)
        #else
        nil
        #endif
    }

    private static func makeSecurityScopedBookmarkData(for url: URL) -> Data? {
        #if os(macOS)
        do {
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        } catch {
            print("[CredentialImportService] Failed to create bookmark: \(error)")
            return nil
        }
        #else
        return nil
        #endif
    }

    private static func makeSecurityScopedReadWriteBookmarkData(for url: URL) -> Data? {
        #if os(macOS)
        do {
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            return try url.bookmarkData(options: [.withSecurityScope])
        } catch {
            print("[CredentialImportService] Failed to create read-write bookmark: \(error)")
            return nil
        }
        #else
        return nil
        #endif
    }

    private static func grokRootURL(fromSelectedURL url: URL) -> URL {
        let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = resourceValues?.isDirectory ?? url.hasDirectoryPath

        if isDirectory {
            if url.lastPathComponent == "bin" || url.lastPathComponent == "downloads" {
                return url.deletingLastPathComponent()
            }
            return url
        }

        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent == "bin" || parent.lastPathComponent == "downloads" {
            return parent.deletingLastPathComponent()
        }
        return parent
    }

    private static func grokRootContainsExecutable(_ rootURL: URL) -> Bool {
        let fileManager = FileManager.default
        let binURL = rootURL.appendingPathComponent("bin/grok")
        if fileManager.fileExists(atPath: binURL.path) || fileManager.isExecutableFile(atPath: binURL.path) {
            return true
        }

        let downloadsURL = rootURL.appendingPathComponent("downloads")
        guard let candidates = try? fileManager.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        return candidates.contains { candidate in
            candidate.lastPathComponent.hasPrefix("grok-")
                && fileManager.isExecutableFile(atPath: candidate.path)
        }
    }

    private static func antigravityRootURL(fromSelectedURL url: URL) -> URL {
        if url.lastPathComponent == "antigravity-oauth-token" {
            return url.deletingLastPathComponent()
        }
        if url.lastPathComponent == ".gemini" {
            return url.appendingPathComponent("antigravity-cli", isDirectory: true)
        }
        return url
    }
}

// MARK: - macOS File Picker Extension

#if os(macOS)
import AppKit
import UniformTypeIdentifiers

public extension CredentialImportService {
    /// Shows a file picker and imports credentials for the specified provider
    static func showImportPanel(
        for providerID: ProviderID,
        account: ProviderAccountKey? = nil,
        completion: @escaping (Result<ImportedCredential, Error>) -> Void
    ) {
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            let isSecondaryAccount = account.map { !$0.isPrimary } ?? false
            panel.message = {
                switch providerID {
                case .openai:
                    return "Select your ~/.codex folder so Limit Counter can follow Codex session rotation without repeated file prompts."
                case .codexTelemetry:
                    return "Select the ~/.codex folder for complete Codex activity, or one log file for limited access."
                case .cursor, .x:
                    return "Select Cursor's globalStorage folder or state.vscdb for local metadata. Use the web session import for live usage."
                case .grok:
                    return "Select your ~/.grok folder so Limit Counter can run /usage locally."
                case .antigravity:
                    return "Select ~/.gemini/antigravity-cli. Limit Counter reads the official CLI session and requests Antigravity quota summary on a 4→7→16→3→21 minute loop (manual refresh is immediate)."
                case .mistral:
                    return "Select ~/.vibe so Limit Counter can estimate Vibe spend from session metadata and message lengths."
                case .meta:
                    return "Select ~/.local/share/muse so Limit Counter can project Muse session spend."
                case .cerebras:
                    return "Select a Cerebras Analytics CSV or a folder containing exported CSV reports."
                default:
                    return "Select credential file for \(providerID.displayName)"
                }
            }()
            panel.prompt = "Import"
            if providerID == .kimi || providerID == .mistral || providerID == .antigravity
                || providerID == .meta {
                panel.allowedContentTypes = [.folder]
            } else if providerID == .cerebras {
                panel.allowedContentTypes = [.folder, .commaSeparatedText, .plainText, .data]
            } else if providerID == .openai || providerID == .codexTelemetry || providerID == .claude
                        || providerID == .chatgpt || providerID == .cursor || providerID == .x
                        || providerID == .gemini || providerID == .grok {
                panel.allowedContentTypes = [.folder, .json, .plainText, .data]
            } else {
                panel.allowedContentTypes = [.json, .plainText, .data]
            }
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = providerID == .openai || providerID == .codexTelemetry || providerID == .claude
                || providerID == .chatgpt || providerID == .cursor || providerID == .x || providerID == .gemini
                || providerID == .kimi || providerID == .grok || providerID == .antigravity
                || providerID == .mistral || providerID == .cerebras || providerID == .meta
            panel.canChooseFiles = providerID != .kimi
                && providerID != .mistral
                && providerID != .antigravity
                && providerID != .meta

            // Suggest starting directory based on provider
            let home = FileManager.default.homeDirectoryForCurrentUser
            switch providerID {
            case .openai:
                panel.directoryURL = home.appendingPathComponent(".codex")
                panel.prompt = "Grant Access"
            case .openaiAPI:
                panel.directoryURL = home
            case .chatgpt:
                panel.directoryURL = home.appendingPathComponent("Library/Application Support/com.openai.chat")
            case .codexTelemetry:
                panel.directoryURL = home.appendingPathComponent(".codex")
            case .claude:
                panel.directoryURL = home.appendingPathComponent(".claude")
            case .cursor, .x:
                // Point to the directory containing state.vscdb
                panel.directoryURL = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage")
            case .devin:
                // Point to the directory containing state.vscdb
                panel.directoryURL = home.appendingPathComponent("Library/Application Support/Devin/User/globalStorage")
            case .gemini:
                panel.directoryURL = home.appendingPathComponent(".gemini")
            case .kimi:
                let currentRoot = home.appendingPathComponent(".kimi-code")
                panel.message = "Select ~/.kimi-code so Limit Counter can follow the Kimi CLI OAuth session and local activity."
                panel.prompt = "Grant Access"
                // Do not gate this on `fileExists`: before Powerbox grants the
                // new folder, the sandbox can report false and incorrectly
                // redirect migrated users back into the old ~/.kimi scope.
                panel.directoryURL = currentRoot
            case .grok:
                panel.directoryURL = home.appendingPathComponent(".grok")
            case .antigravity:
                panel.directoryURL = home.appendingPathComponent(".gemini", isDirectory: true)
                panel.prompt = "Grant Access"
            case .mistral:
                panel.directoryURL = home.appendingPathComponent(".vibe")
                panel.prompt = "Grant Access"
            case .meta:
                // Prefer the real user home over a sandboxed container home so the
                // panel opens on ~/.local/share/muse when that path exists.
                let homePath = NSHomeDirectory()
                let realHome: String
                if let range = homePath.range(of: "/Library/Containers/") {
                    realHome = String(homePath[..<range.lowerBound])
                } else {
                    realHome = homePath
                }
                panel.directoryURL = URL(fileURLWithPath: realHome, isDirectory: true)
                    .appendingPathComponent(".local/share/muse", isDirectory: true)
                panel.prompt = "Grant Access"
            case .deepseek:
                panel.directoryURL = home
            case .cerebras:
                panel.directoryURL = home.appendingPathComponent("Downloads")
            case .ollama, .openrouter, .qwen, .mimo, .minimax, .heatmap:
                break
            }

            // A second account lives in a sibling folder of the primary's, and
            // those folders are dot-folders the panel would otherwise hide.
            if isSecondaryAccount {
                panel.showsHiddenFiles = true
                switch providerID {
                case .claude:
                    panel.message = "Select the Claude Code config folder for this account — the folder your CLAUDE_CONFIG_DIR points at, for example ~/.claude-work."
                    panel.prompt = "Grant Access"
                    panel.directoryURL = home
                case .openai:
                    panel.message = "Select the CODEX_HOME folder for this account, for example ~/.codex-work, so Limit Counter can follow its auth.json rotation."
                    panel.prompt = "Grant Access"
                    panel.directoryURL = home
                case .gemini, .grok, .antigravity, .kimi, .mistral, .meta:
                    panel.message = "Select the data folder the other account of \(providerID.displayName) signs in from."
                    panel.directoryURL = home
                default:
                    break
                }
            }

            panel.begin { result in
                guard result == .OK, let url = panel.url else {
                    completion(.failure(ImportError.userCancelled))
                    return
                }

                // Start the Powerbox grant before validating the selection.
                // Sandboxed file metadata checks can otherwise fail even though
                // the user selected the folder explicitly.
                let didStartAccess = url.startAccessingSecurityScopedResource()
                defer {
                    if didStartAccess {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                do {
                    let credential = try importFromURL(url, for: providerID)
                    completion(.success(credential))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }
}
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

// MARK: - Codex Session Client

/// Who a Codex token belongs to, read from the ChatGPT claims the access token
/// carries. `accountID` is the ChatGPT workspace, which everyone in a Team
/// workspace shares; `accountUserID` is the person within it.
nonisolated struct CodexAccountIdentity: Equatable, Codable {
    let accountID: String
    let accountUserID: String?
    /// Not part of who the account is: a rotated token has a new expiry.
    var expiresAt: Date?

    init(accountID: String, accountUserID: String?, expiresAt: Date? = nil) {
        self.accountID = accountID
        self.accountUserID = accountUserID
        self.expiresAt = expiresAt
    }

    static func decode(accessToken: String) -> CodexAccountIdentity? {
        let parts = accessToken.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let accountID = nonEmpty(auth["chatgpt_account_id"]) else {
            return nil
        }
        return CodexAccountIdentity(
            accountID: accountID,
            accountUserID: nonEmpty(auth["chatgpt_account_user_id"]),
            expiresAt: (claims["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        )
    }

    /// The same person in the same workspace. When either side has no
    /// per-person id, only the workspace can be compared.
    func isSameAccount(as other: CodexAccountIdentity) -> Bool {
        guard accountID == other.accountID else { return false }
        guard let mine = accountUserID, let theirs = other.accountUserID else { return true }
        return mine == theirs
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The ChatGPT account each Codex account in the app was granted as. A
/// granted folder is only followed while its `auth.json` still belongs to
/// that account: the Codex desktop app and a bare `codex login` sign in to
/// `~/.codex` whatever `CODEX_HOME` other accounts use, and adopting the new
/// sign-in showed a second account's quota under the first account's name.
enum CodexAccountPin {
    static let accountIDKey = "codexPinnedAccountID"
    static let accountUserIDKey = "codexPinnedAccountUserID"

    /// Pinned fields win. A grant from before pinning is pinned by the token
    /// it stored when it was granted, then by the account id it stored.
    static func pinned(in credential: ProviderCredential) -> CodexAccountIdentity? {
        let fields = credential.extraFields ?? [:]
        if let accountID = fields[accountIDKey], !accountID.isEmpty {
            let userID = fields[accountUserIDKey].flatMap { $0.isEmpty ? nil : $0 }
            return CodexAccountIdentity(accountID: accountID, accountUserID: userID)
        }
        if let token = credential.normalizedAccessToken,
           let identity = CodexAccountIdentity.decode(accessToken: token) {
            return CodexAccountIdentity(accountID: identity.accountID, accountUserID: identity.accountUserID)
        }
        if let accountID = credential.normalizedAccountIdentifier {
            return CodexAccountIdentity(accountID: accountID, accountUserID: nil)
        }
        return nil
    }

    static func isPinned(_ credential: ProviderCredential) -> Bool {
        !(credential.extraFields?[accountIDKey] ?? "").isEmpty
    }

    /// The stored credential with a newer token of the same account, and the
    /// pin written out. The stored token is the account's own fallback once
    /// its folder is signed in to someone else, so it is kept current.
    static func updated(
        _ stored: ProviderCredential,
        accessToken: String,
        identity: CodexAccountIdentity
    ) -> ProviderCredential {
        var fields = stored.extraFields ?? [:]
        fields[accountIDKey] = identity.accountID
        if let userID = identity.accountUserID {
            fields[accountUserIDKey] = userID
        }
        return ProviderCredential(
            accessToken: accessToken,
            accountIdentifier: identity.accountID,
            customEndpoint: stored.customEndpoint,
            extraFields: fields,
            bookmarkData: stored.bookmarkData
        )
    }
}

/// What a Codex account should fetch with.
enum CodexCredentialResolution {
    /// The credential to use. `rotatedToken` is set when the granted folder
    /// holds a newer token of the pinned account than the stored one.
    case use(ProviderCredential, identity: CodexAccountIdentity?, rotatedToken: Bool)
    /// The granted folder is signed in to a different ChatGPT account.
    /// `backup` is the account's own stored token while it is still valid.
    case switched(
        folder: String?,
        pinned: CodexAccountIdentity,
        current: CodexAccountIdentity,
        backup: ProviderCredential?
    )
}

enum CodexSessionCredentialReader {
    /// A stored token this close to expiry is not worth sending.
    static let backupExpiryMargin: TimeInterval = 5 * 60

    static func resolve(
        _ stored: ProviderCredential,
        authFile: CodexSessionCredentialValues?,
        now: Date
    ) -> CodexCredentialResolution {
        let storedIdentity = stored.normalizedAccessToken.flatMap(CodexAccountIdentity.decode(accessToken:))
        guard let authFile else {
            return .use(stored, identity: storedIdentity, rotatedToken: false)
        }

        let fileIdentity = CodexAccountIdentity.decode(accessToken: authFile.accessToken)
            ?? authFile.accountIdentifier.map { CodexAccountIdentity(accountID: $0, accountUserID: nil) }
        let rotated = ProviderCredential(
            accessToken: authFile.accessToken,
            accountIdentifier: fileIdentity?.accountID ?? stored.accountIdentifier,
            customEndpoint: stored.customEndpoint,
            extraFields: stored.extraFields,
            bookmarkData: stored.bookmarkData
        )
        guard let pinned = CodexAccountPin.pinned(in: stored),
              let fileIdentity,
              !fileIdentity.isSameAccount(as: pinned) else {
            return .use(
                rotated,
                identity: fileIdentity,
                rotatedToken: authFile.accessToken != stored.normalizedAccessToken
            )
        }

        var backup: ProviderCredential?
        if let storedIdentity,
           storedIdentity.isSameAccount(as: pinned),
           let expiresAt = storedIdentity.expiresAt,
           expiresAt.timeIntervalSince(now) > backupExpiryMargin {
            backup = ProviderCredential(
                accessToken: stored.accessToken,
                accountIdentifier: storedIdentity.accountID,
                customEndpoint: stored.customEndpoint,
                extraFields: stored.extraFields,
                bookmarkData: stored.bookmarkData
            )
        }
        return .switched(
            folder: stored.normalizedCustomEndpoint,
            pinned: pinned,
            current: fileIdentity,
            backup: backup
        )
    }

    static func readAuthFile(for credentials: ProviderCredential) -> CodexSessionCredentialValues? {
        guard let source = credentials.extraFields?["codexAuthSource"],
              source == "directory" || source == "file",
              let scopedURL = resolvedScopedURL(from: credentials, source: source) else {
            return nil
        }

        let didStartAccessing = scopedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                scopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let authURL = source == "directory"
            ? scopedURL.appendingPathComponent("auth.json")
            : scopedURL
        guard let data = try? Data(contentsOf: authURL, options: [.mappedIfSafe]),
              data.count <= 2 * 1024 * 1024,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return CodexSessionCredentialParser.parse(json)
    }

    private static func resolvedScopedURL(
        from credentials: ProviderCredential,
        source: String
    ) -> URL? {
        let bookmarkData = credentials.bookmarkData
            ?? credentials.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
        if let bookmarkData {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }

        guard let path = credentials.normalizedCustomEndpoint else { return nil }
        return URL(fileURLWithPath: path, isDirectory: source == "directory")
    }
}

/// Raised when a Codex account's granted folder is signed in to another
/// ChatGPT account and the account has nothing of its own left to show. The
/// coordinator must not keep the previous snapshot: once the folder switched,
/// that snapshot may already be the other account's.
nonisolated struct CodexAccountSwitchedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The last reading each Codex account fetched with a token proven to be its
/// own: meters only, never tokens. It stands in while the account's folder is
/// signed in to someone else, until each window resets.
enum CodexVerifiedReadingCache {
    struct Entry: Codable {
        let snapshot: QuotaSnapshot
        let identity: CodexAccountIdentity
    }

    static func key(for account: ProviderAccountKey) -> String {
        "codex.verifiedReading.v1.\(account.rawValue)"
    }

    static func load(for account: ProviderAccountKey, defaults: UserDefaults) -> Entry? {
        guard let data = defaults.data(forKey: key(for: account)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    static func save(_ snapshot: QuotaSnapshot, identity: CodexAccountIdentity, for account: ProviderAccountKey, defaults: UserDefaults) {
        let entry = Entry(snapshot: snapshot.withSignals([]), identity: identity)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        defaults.set(data, forKey: key(for: account))
    }

    /// The cached reading of `pinned`, with windows that have since reset
    /// dropped, dated to when it was taken. Nil when nothing current is left.
    static func standIn(
        for account: ProviderAccountKey,
        pinned: CodexAccountIdentity,
        now: Date,
        defaults: UserDefaults
    ) -> QuotaSnapshot? {
        guard let entry = load(for: account, defaults: defaults),
              entry.identity.isSameAccount(as: pinned) else {
            return nil
        }
        let cached = entry.snapshot
        let windows = cached.windows.filter { window in
            guard let resetDate = window.resetDate else { return false }
            return resetDate > now
        }
        guard !windows.isEmpty else { return nil }
        return QuotaSnapshot(
            id: cached.id,
            providerID: cached.providerID,
            displayName: cached.displayName,
            planName: cached.planName,
            windows: windows,
            stats: cached.stats,
            balances: cached.balances,
            signals: [],
            events: cached.events,
            analyticsBuckets: cached.analyticsBuckets,
            fetchState: cached.fetchState,
            fetchedAt: cached.fetchedAt,
            resetCredits: cached.resetCredits,
            accountSlot: cached.accountSlot,
            accountLabel: cached.accountLabel,
            accountFingerprint: cached.accountFingerprint
        )
    }
}

/// Which ChatGPT account each Codex account last fetched as, so two accounts
/// in the app that read the same ChatGPT account can say so instead of
/// showing identical meters under two names.
enum CodexAccountIdentityRegistry {
    struct Entry: Codable {
        let identity: CodexAccountIdentity
        let seenAt: Date
    }

    static let key = "codex.accountIdentities.v1"
    /// A removed account stops counting once it has not fetched for this long.
    static let freshness: TimeInterval = 24 * 60 * 60

    static func record(_ identity: CodexAccountIdentity, for account: ProviderAccountKey, now: Date, defaults: UserDefaults) {
        var entries = load(defaults: defaults)
        entries[account.rawValue] = Entry(identity: identity, seenAt: now)
        entries = entries.filter { now.timeIntervalSince($0.value.seenAt) <= freshness }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }

    /// Other accounts that recently fetched as `identity`.
    static func accounts(
        matching identity: CodexAccountIdentity,
        excluding account: ProviderAccountKey,
        now: Date,
        defaults: UserDefaults
    ) -> [String] {
        load(defaults: defaults)
            .filter { rawValue, entry in
                rawValue != account.rawValue
                    && now.timeIntervalSince(entry.seenAt) <= freshness
                    && entry.identity.isSameAccount(as: identity)
            }
            .keys
            .sorted()
    }

    private static func load(defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return entries
    }
}

/// Where a Codex account's rotated token and pin are saved. A protocol, not
/// a stored `@Sendable async` closure: converting the keychain closure under
/// the app's default MainActor isolation handed it a corrupt account key and
/// crashed the first sync that saved a token.
protocol CodexCredentialSaving {
    @MainActor func save(_ credential: ProviderCredential, for account: ProviderAccountKey)
}

/// Writes a rotated token and the pin back over the same grant only: an
/// account re-imported meanwhile keeps its new grant.
struct KeychainCodexCredentialSaver: CodexCredentialSaving {
    @MainActor func save(_ credential: ProviderCredential, for account: ProviderAccountKey) {
        guard let current = KeychainService.shared.credential(for: account),
              current.customEndpoint == credential.customEndpoint,
              let currentPin = CodexAccountPin.pinned(in: current),
              let newPin = CodexAccountPin.pinned(in: credential),
              currentPin.isSameAccount(as: newPin) else {
            return
        }
        if !KeychainService.shared.save(credential, for: account) {
            print("[CodexSessionProvider] Failed to save the rotated Codex session for \(account.rawValue)")
        }
    }
}

/// Fetches Codex usage via the ChatGPT-authenticated session (the "wham/usage" endpoint).
/// Returns 5-hour and 7-day rolling windows used by the Codex CLI.
public struct CodexSessionProviderClient: AccountScopedProviderClient {
    public let providerID: ProviderID = .openai

    private let session: URLSession
    private let decoder = JSONDecoder()
    private let endpointURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private let readingDefaults: UserDefaults?
    private let credentialSaver: any CodexCredentialSaving
    private let apiUsageLane: APIUsageReportLane

    public init(session: URLSession = .shared) {
        self.init(session: session, readingDefaults: nil, credentialSaver: KeychainCodexCredentialSaver())
    }

    /// `readingDefaults` holds the verified readings and the identity
    /// registry; `nil` is the app group.
    init(
        session: URLSession,
        readingDefaults: UserDefaults?,
        credentialSaver: any CodexCredentialSaving,
        apiUsageLane: APIUsageReportLane = .shared
    ) {
        self.session = session
        self.readingDefaults = readingDefaults
        self.credentialSaver = credentialSaver
        self.apiUsageLane = apiUsageLane
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.openai), userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
        // The organisation's API bill rides beside the ChatGPT subscription
        // meters as its own Usage Credits row; it never replaces them.
        return await apiUsageLane.attaching(.openai, to: snapshot, credentials: credentials)
    }

    private func fetchAccountSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        guard let stored = credentials else { throw ProviderFetchError.notConfigured }
        let now = Date()
        let defaults = readingDefaults
            ?? UserDefaults(suiteName: "group.com.chrisizatt.LLMUsageCounter")
            ?? .standard
        let resolution = CodexSessionCredentialReader.resolve(
            stored,
            authFile: CodexSessionCredentialReader.readAuthFile(for: stored),
            now: now
        )

        switch resolution {
        case .use(let credential, let identity, let rotatedToken):
            let snapshot = try await fetchUsage(credentials: credential)
            guard let identity else { return snapshot }
            if rotatedToken || !CodexAccountPin.isPinned(stored),
               let token = credential.normalizedAccessToken {
                let updated = CodexAccountPin.updated(stored, accessToken: token, identity: identity)
                await credentialSaver.save(updated, for: account)
            }
            return verified(snapshot, identity: identity, account: account, now: now, defaults: defaults)

        case .switched(let folder, let pinned, let current, let backup):
            let currentIsTracked = !CodexAccountIdentityRegistry.accounts(
                matching: current,
                excluding: account,
                now: now,
                defaults: defaults
            ).isEmpty
            print("[CodexSessionProvider] \(account.rawValue): granted folder is now signed in to another ChatGPT account")

            if let backup,
               let token = backup.normalizedAccessToken,
               let identity = CodexAccountIdentity.decode(accessToken: token) {
                do {
                    let snapshot = try await fetchUsage(credentials: backup)
                    let signal = Self.switchedSignal(
                        folder: folder,
                        currentIsTracked: currentIsTracked,
                        fallback: .savedSession(expiresAt: identity.expiresAt ?? now),
                        now: now
                    )
                    let result = verified(snapshot, identity: identity, account: account, now: now, defaults: defaults)
                    return result.withSignals(result.signals + [signal])
                } catch {
                    print("[CodexSessionProvider] \(account.rawValue): saved session failed: \(error.localizedDescription)")
                }
            }

            if let standIn = CodexVerifiedReadingCache.standIn(
                for: account,
                pinned: pinned,
                now: now,
                defaults: defaults
            ) {
                let signal = Self.switchedSignal(
                    folder: folder,
                    currentIsTracked: currentIsTracked,
                    fallback: .lastReading(takenAt: standIn.fetchedAt),
                    now: now
                )
                return standIn.withSignals([signal])
            }

            throw CodexAccountSwitchedError(
                message: Self.switchedSignal(
                    folder: folder,
                    currentIsTracked: currentIsTracked,
                    fallback: .none,
                    now: now
                ).message
            )
        }
    }

    /// Files a reading fetched with the account's own token: cached for the
    /// stand-in, recorded in the registry, and flagged when another Codex
    /// account in the app reads the same ChatGPT account.
    private func verified(
        _ snapshot: QuotaSnapshot,
        identity: CodexAccountIdentity,
        account: ProviderAccountKey,
        now: Date,
        defaults: UserDefaults
    ) -> QuotaSnapshot {
        CodexVerifiedReadingCache.save(snapshot, identity: identity, for: account, defaults: defaults)
        CodexAccountIdentityRegistry.record(identity, for: account, now: now, defaults: defaults)
        let duplicates = CodexAccountIdentityRegistry.accounts(
            matching: identity,
            excluding: account,
            now: now,
            defaults: defaults
        )
        guard !duplicates.isEmpty else { return snapshot }
        let signal = QuotaSignal(
            kind: .scheduledReset,
            title: "Same ChatGPT account as another Codex meter",
            message: "This Codex account and another one here read the same ChatGPT account, so their meters match. Grant each account the CODEX_HOME folder signed in to it in Settings.",
            severity: .warning,
            confidence: 1,
            detectedAt: now
        )
        return snapshot.withSignals(snapshot.signals + [signal])
    }

    enum SwitchedFallback {
        case savedSession(expiresAt: Date)
        case lastReading(takenAt: Date)
        case none
    }

    /// Absolute dates only: the message feeds the CloudKit status hash, so it
    /// must read the same on every fetch that falls back the same way.
    static func switchedSignal(
        folder: String?,
        currentIsTracked: Bool,
        fallback: SwitchedFallback,
        now: Date
    ) -> QuotaSignal {
        let path = folder.map { Self.abbreviatedHomePath($0) }
        let where_ = path.map { "\($0) is" } ?? "The granted Codex folder is"
        let who = currentIsTracked
            ? "the ChatGPT account another Codex meter here tracks"
            : "a different ChatGPT account"
        let fix = path.map { "Sign it back in with `CODEX_HOME=\($0) codex login`, or grant this account's own folder in Settings." }
            ?? "Sign the folder back in to this account, or grant this account's own folder in Settings."
        let detail: String
        switch fallback {
        case .savedSession(let expiresAt):
            detail = "These meters use this account's saved session, which expires \(stamp(expiresAt))."
        case .lastReading(let takenAt):
            detail = "These meters are this account's reading from \(stamp(takenAt)), kept until each window resets."
        case .none:
            detail = "This account's quota can't be read without showing that account's."
        }
        return QuotaSignal(
            kind: .scheduledReset,
            title: "Codex folder signed in to another account",
            message: "\(where_) now signed in to \(who). \(detail) \(fix)",
            severity: .warning,
            confidence: 1,
            detectedAt: now
        )
    }

    static func abbreviatedHomePath(_ path: String) -> String {
        guard let range = path.range(of: #"^/Users/[^/]+"#, options: .regularExpression) else { return path }
        return "~" + path[range.upperBound...]
    }

    private static func stamp(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    private func fetchUsage(credentials: ProviderCredential) async throws -> QuotaSnapshot {
        guard let accessToken = credentials.normalizedAccessToken else {
            print("[CodexSessionProvider] Missing access token")
            throw ProviderFetchError.notConfigured
        }
        guard let accountID = credentials.normalizedAccountIdentifier else {
            print("[CodexSessionProvider] Missing account ID")
            throw ProviderFetchError.notConfigured
        }

        print("[CodexSessionProvider] Fetching usage for account: \(accountID.prefix(8))...")

        let request = makeRequest(accessToken: accessToken, accountID: accountID)
        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            print("[CodexSessionProvider] Invalid response type")
            throw ProviderFetchError.unknown
        }

        print("[CodexSessionProvider] HTTP status: \(httpResponse.statusCode)")

        switch httpResponse.statusCode {
        case 200..<300:
            break
        case 401, 403:
            print("[CodexSessionProvider] Authentication failed (\(httpResponse.statusCode))")
            throw ProviderFetchError.invalidCredential
        case 429:
            print("[CodexSessionProvider] Rate limited")
            throw ProviderFetchError.rateLimited
        default:
            print("[CodexSessionProvider] Unexpected status: \(httpResponse.statusCode)")
            if let responseBody = String(data: data, encoding: .utf8) {
                print("[CodexSessionProvider] Response: \(responseBody.prefix(500))")
            }
            throw ProviderFetchError.parsingError("HTTP \(httpResponse.statusCode)")
        }

        if let responseBody = String(data: data, encoding: .utf8) {
            print("[CodexSessionProvider] Response body (first 500 chars): \(responseBody.prefix(500))")
        }

        let payload: CodexUsagePayload
        do {
            payload = try decoder.decode(CodexUsagePayload.self, from: data)
            print("[CodexSessionProvider] Decoded payload - primary: \(payload.primaryWindow != nil), secondary: \(payload.secondaryWindow != nil)")
        } catch {
            print("[CodexSessionProvider] Decode error: \(error)")
            throw ProviderFetchError.parsingError("Unable to decode Codex usage: \(error.localizedDescription)")
        }

        // The banked "usage limit resets" behind the Codex app's panel ride on
        // two sibling endpoints; the usage payload only carries the count.
        let resetCredits = await CodexResetCreditsFetcher(session: session).summary(
            usageCount: payload.resetCredits?.availableCount,
            accessToken: accessToken,
            accountID: accountID
        )
        return normalize(payload: payload, accountID: accountID).withResetCredits(resetCredits)
    }

    private func makeRequest(accessToken: String, accountID: String) -> URLRequest {
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func normalize(payload: CodexUsagePayload, accountID: String) -> QuotaSnapshot {
        let now = Date()
        var aggregateWindows: [QuotaWindow] = []
        var additionalWindows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []

        // The API's primary/secondary positions are not semantic. The
        // account-wide 5-hour allowance is available on Plus and lower plans,
        // while Pro and Pro Lite intentionally receive only a weekly window.
        if shouldDisplayAggregateFiveHourLimit(planType: payload.planType),
           let fiveHour = aggregateFiveHourWindow(in: payload) {
            aggregateWindows.append(
                quotaWindow(
                    from: fiveHour,
                    label: "5H",
                    windowKind: .session,
                    subtitle: "5-hour rolling window"
                )
            )
        }

        if let weekly = aggregateWeeklyWindow(in: payload) {
            aggregateWindows.append(
                quotaWindow(
                    from: weekly,
                    label: "Weekly",
                    windowKind: .weekly,
                    subtitle: "7-day rolling window"
                )
            )
        }

        for additionalLimit in payload.additionalRateLimits {
            guard let rateLimit = additionalLimit.rateLimit else { continue }
            let name = additionalLimit.displayName

            switch additionalLimitKind(for: name) {
            case .spark:
                // Surface the 5-hour "Extra limits" window above the weekly meter so
                // the short rolling allowance is visible first.
                if let fiveHour = fiveHourWindow(in: rateLimit) {
                    additionalWindows.append(
                        quotaWindow(
                            from: fiveHour,
                            label: "⚡ Spark 5H",
                            windowKind: .session,
                            subtitle: "5-hour rolling window"
                        )
                    )
                }

                if let weekly = weeklyWindow(in: rateLimit) {
                    additionalWindows.append(
                        quotaWindow(
                            from: weekly,
                            label: "⚡ Spark Weekly",
                            windowKind: .weekly,
                            subtitle: "7-day usage limit"
                        )
                    )
                }

            case .lunaReserve:
                guard let weekly = weeklyWindow(in: rateLimit) else { continue }
                additionalWindows.append(
                    quotaWindow(
                        from: weekly,
                        label: "🌙 Luna Reserve Weekly",
                        windowKind: .weekly,
                        subtitle: "Separate 7-day Luna Reserve allowance"
                    )
                )

            case nil:
                continue
            }

        }

        if let credits = payload.credits,
           let balance = credits.balance {
            balances.append(
                QuotaBalance(
                    label: "Credits Remaining",
                    amount: balance,
                    unit: "credits",
                    subtitle: "Use credits beyond plan limits"
                )
            )
        }

        return QuotaSnapshot(
            providerID: .openai,
            displayName: "Codex",
            planName: chatGPTPlanName(from: payload.planType),
            windows: aggregateWindows + additionalWindows,
            balances: balances,
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func quotaWindow(
        from window: CodexWindow,
        label: String,
        windowKind: QuotaWindowKind,
        subtitle: String
    ) -> QuotaWindow {
        let totalSeconds = Double(window.limitWindowSeconds)
        let usedSeconds = totalSeconds * (window.usedPercent / 100.0)
        let resetDate = Date(timeIntervalSince1970: Double(window.resetAt))

        return QuotaWindow(
            label: label,
            windowKind: windowKind,
            used: usedSeconds / 3600.0,
            total: totalSeconds / 3600.0,
            resetDate: resetDate,
            unit: "hrs",
            subtitle: subtitle
        )
    }

    private enum CodexAdditionalLimitKind {
        case spark
        case lunaReserve
    }

    private func additionalLimitKind(for name: String) -> CodexAdditionalLimitKind? {
        let normalizedName = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if normalizedName.contains("53codexspark") {
            return .spark
        }
        if normalizedName.contains("gptreserve") || normalizedName.contains("lunareserve") {
            return .lunaReserve
        }
        return nil
    }

    private func aggregateWeeklyWindow(in payload: CodexUsagePayload) -> CodexWindow? {
        [payload.primaryWindow, payload.secondaryWindow]
            .compactMap { $0 }
            .first { $0.limitWindowSeconds >= 6 * 24 * 60 * 60 }
    }

    private func aggregateFiveHourWindow(in payload: CodexUsagePayload) -> CodexWindow? {
        [payload.primaryWindow, payload.secondaryWindow]
            .compactMap { $0 }
            .first { (4 * 60 * 60 ... 6 * 60 * 60).contains($0.limitWindowSeconds) }
    }

    private func shouldDisplayAggregateFiveHourLimit(planType: String?) -> Bool {
        guard let planType = planType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !planType.isEmpty else {
            return false
        }
        return planType == "free"
            || planType == "go"
            || planType == "plus"
            || planType.contains("plus")
    }

    private func weeklyWindow(in rateLimit: CodexRateLimit) -> CodexWindow? {
         [rateLimit.primaryWindow, rateLimit.secondaryWindow]
             .compactMap { $0 }
             .first { $0.limitWindowSeconds >= 6 * 24 * 60 * 60 }
     }

    /// The short rolling "Extra limits" window (the 5-hour allowance) for a
    /// Codex Spark additional limit. Picks the non-weekly window so it can be
    /// surfaced above the weekly meter.
    private func fiveHourWindow(in rateLimit: CodexRateLimit) -> CodexWindow? {
         [rateLimit.primaryWindow, rateLimit.secondaryWindow]
             .compactMap { $0 }
             .first { $0.limitWindowSeconds < 6 * 24 * 60 * 60 }
     }

    private func chatGPTPlanName(from planType: String?) -> String {
        guard let planType = planType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !planType.isEmpty else {
            return "Plan"
        }

        switch planType.lowercased() {
        case "plus":
            return "Plus"
        case "pro":
            return "Pro"
        case "prolite":
            return "Pro Lite"
        case "go":
            return "Go"
        case "free":
            return "Free"
        default:
            return planType.capitalized
        }
    }
}

// MARK: - Codex Usage Payload Models

private struct CodexUsagePayload: Decodable {
    let rateLimit: CodexRateLimit?
    let additionalRateLimits: [CodexAdditionalRateLimit]
    let credits: CodexCredits?
    let planType: String?
    let resetCredits: CodexResetCreditsSummaryPayload?

    enum CodingKeys: String, CodingKey {
        case rateLimit = "rate_limit"
        case additionalRateLimits = "additional_rate_limits"
        case credits
        case planType = "plan_type"
        case resetCredits = "rate_limit_reset_credits"
    }

    var primaryWindow: CodexWindow? { rateLimit?.primaryWindow }
    var secondaryWindow: CodexWindow? { rateLimit?.secondaryWindow }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rateLimit = try container.decodeIfPresent(CodexRateLimit.self, forKey: .rateLimit)
        additionalRateLimits = try container.decodeIfPresent([CodexAdditionalRateLimit].self, forKey: .additionalRateLimits) ?? []
        credits = try container.decodeIfPresent(CodexCredits.self, forKey: .credits)
        planType = try container.decodeIfPresent(String.self, forKey: .planType)
        resetCredits = try? container.decodeIfPresent(CodexResetCreditsSummaryPayload.self, forKey: .resetCredits)
    }
}

/// `rate_limit_reset_credits` on the usage payload: just the counts.
private struct CodexResetCreditsSummaryPayload: Decodable {
    let availableCount: Int?
    let applicableAvailableCount: Int?

    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count"
        case applicableAvailableCount = "applicable_available_count"
    }
}

// MARK: - Codex banked reset credits

/// Parses the two endpoints behind the Codex app's "Usage limit resets"
/// panel.
///
/// `GET /wham/rate-limit-reset-credits` lists the credits themselves
/// (`{credits: [{id, reset_type, status, granted_at, expires_at, title,
/// description}], available_count, total_earned_count, ...}`) and
/// `GET /wham/rate-limit-reset-credits/history` the granted/used events
/// (`{events: [{id, kind, occurred_at}], window_start, as_of, next_cursor}`)
/// for the last thirty days. Both are read with `JSONSerialization` so an
/// extra or renamed field never blanks the meter.
nonisolated enum CodexResetCreditsParser {
    struct Details: Equatable {
        let credits: [QuotaResetCredit]
        let availableCount: Int
        let earnedCount: Int?
    }

    static func parseDetails(_ data: Data) throws -> Details {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Codex reset credits were not a JSON object.")
        }
        let credits = (root["credits"] as? [[String: Any]] ?? []).compactMap { item -> QuotaResetCredit? in
            guard let id = string(item["id"] ?? item["credit_id"]) else { return nil }
            return QuotaResetCredit(
                id: id,
                status: string(item["status"]),
                grantedAt: parseDate(string(item["granted_at"] ?? item["created_at"])),
                expiresAt: parseDate(string(item["expires_at"])),
                title: string(item["title"]),
                note: string(item["description"]) ?? string(item["reset_type"])
            )
        }
        let availableCount = integer(root["available_count"])
            ?? credits.filter(\.isAvailable).count
        return Details(
            credits: credits,
            availableCount: availableCount,
            earnedCount: integer(root["total_earned_count"])
        )
    }

    static func parseHistory(_ data: Data) throws -> [QuotaResetCreditEvent] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Codex reset history was not a JSON object.")
        }
        let events = (root["events"] as? [[String: Any]] ?? []).compactMap { item -> QuotaResetCreditEvent? in
            guard let id = string(item["id"]),
                  let rawKind = string(item["kind"])?.lowercased(),
                  let occurredAt = parseDate(string(item["occurred_at"])) else {
                return nil
            }
            let kind: QuotaResetCreditEventKind
            switch rawKind {
            case "granted", "received", "earned":
                kind = .granted
            case "used", "redeemed", "consumed":
                kind = .used
            case "expired":
                kind = .expired
            default:
                return nil
            }
            return QuotaResetCreditEvent(id: id, kind: kind, occurredAt: occurredAt)
        }
        return events.sorted { $0.occurredAt > $1.occurredAt }
    }

    static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds > 1_000_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}

/// Fetches the banked reset credits alongside each Codex usage refresh,
/// re-reading the detail endpoints only when the count changed or the last
/// read is half an hour old.
struct CodexResetCreditsFetcher {
    static let redeemHint = "Redeem it in the Codex app (Settings → Usage & billing) or with /usage in the Codex CLI."

    private static let cacheKeyPrefix = "codex.resetCredits.cache.v1"
    private static let refreshInterval: TimeInterval = 30 * 60
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    private let session: URLSession
    private let defaults: UserDefaults
    private let detailsURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
    private let historyURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/history")!

    init(session: URLSession, defaults: UserDefaults? = nil) {
        self.session = session
        self.defaults = defaults ?? UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    /// Banked credits belong to one ChatGPT account, and every Codex account
    /// refreshes through this fetcher, so each account files its own summary.
    /// One shared entry let a second account show the first account's
    /// credits for up to half an hour, then overwrite them with its own.
    static func cacheKey(forAccountID accountID: String) -> String {
        "\(cacheKeyPrefix).\(accountID)"
    }

    func summary(
        usageCount: Int?,
        accessToken: String,
        accountID: String,
        now: Date = Date()
    ) async -> QuotaResetCreditSummary? {
        let cacheKey = Self.cacheKey(forAccountID: accountID)
        let cached = loadCache(forKey: cacheKey)
        let needsRefresh: Bool
        if let cached {
            needsRefresh = (usageCount != nil && usageCount != cached.availableCount)
                || now.timeIntervalSince(cached.observedAt) >= Self.refreshInterval
        } else {
            needsRefresh = true
        }

        guard needsRefresh else { return cached }

        async let detailsData = fetch(detailsURL, accessToken: accessToken, accountID: accountID)
        async let historyData = fetch(historyURL, accessToken: accessToken, accountID: accountID)
        let details = await detailsData.flatMap { try? CodexResetCreditsParser.parseDetails($0) }
        let history = await historyData.flatMap { try? CodexResetCreditsParser.parseHistory($0) }

        guard details != nil || history != nil || usageCount != nil || cached != nil else {
            return nil
        }

        let fetchedSomething = details != nil || history != nil
        let summary = QuotaResetCreditSummary(
            // The just-read quota surface carries the current total count,
            // not applicable_available_count. Supplemental details can lag a
            // redemption, so they must not resurrect a reset usage says is gone.
            availableCount: usageCount ?? details?.availableCount ?? cached?.availableCount ?? 0,
            earnedCount: details?.earnedCount ?? cached?.earnedCount,
            credits: details?.credits ?? cached?.credits ?? [],
            history: history ?? cached?.history ?? [],
            redeemHint: Self.redeemHint,
            observedAt: fetchedSomething ? now : (cached?.observedAt ?? now)
        )
        if fetchedSomething || usageCount != nil {
            // Keep an authoritative count even if the detail requests fail.
            // Retain the old detail timestamp above so their retry cadence is
            // unchanged; a later missing usage count now falls back to zero.
            saveCache(summary, forKey: cacheKey)
        }
        print("[CodexSessionProvider] Reset credits: \(summary.availableCount) available, \(summary.history.count) history events (details: \(details != nil), history: \(history != nil))")
        return summary
    }

    private func fetch(_ url: URL, accessToken: String, accountID: String) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            print("[CodexSessionProvider] Reset credits endpoint \(url.lastPathComponent) returned HTTP \(http.statusCode)")
            return nil
        }
        return data
    }

    private func loadCache(forKey cacheKey: String) -> QuotaResetCreditSummary? {
        guard let data = defaults.data(forKey: cacheKey) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(QuotaResetCreditSummary.self, from: data)
    }

    private func saveCache(_ summary: QuotaResetCreditSummary, forKey cacheKey: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(summary) else { return }
        defaults.set(data, forKey: cacheKey)
    }
}

private struct CodexRateLimit: Decodable {
    let primaryWindow: CodexWindow?
    let secondaryWindow: CodexWindow?

    enum CodingKeys: String, CodingKey {
        case primaryWindow = "primary_window"
        case secondaryWindow = "secondary_window"
    }
}

private struct CodexAdditionalRateLimit: Decodable {
    let limitName: String?
    let meteredFeature: String?
    let rateLimit: CodexRateLimit?

    enum CodingKeys: String, CodingKey {
        case limitName = "limit_name"
        case meteredFeature = "metered_feature"
        case rateLimit = "rate_limit"
    }

    var displayName: String {
        let rawName = limitName ?? meteredFeature ?? "Additional Codex"
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Additional Codex" : trimmed
    }
}

private struct CodexWindow: Decodable {
    let usedPercent: Double
    let limitWindowSeconds: Int
    let resetAfterSeconds: Int
    let resetAt: Int

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case limitWindowSeconds = "limit_window_seconds"
        case resetAfterSeconds = "reset_after_seconds"
        case resetAt = "reset_at"
    }
}

private struct CodexCredits: Decodable {
    let balance: Double?

    enum CodingKeys: String, CodingKey {
        case balance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let numericBalance = try? container.decodeIfPresent(Double.self, forKey: .balance) {
            balance = numericBalance
        } else if let stringBalance = try? container.decodeIfPresent(String.self, forKey: .balance) {
            balance = Double(stringBalance)
        } else {
            balance = nil
        }
    }
}

// MARK: - Devin Provider Client

public struct DevinProviderClient: ProviderClient {
    public let providerID: ProviderID = .devin

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        print("[DevinProvider] Reading cached plan info from local state DB...")

        // Check if user has configured a custom file path
        var customPath: URL?
        var bookmarkData: Data?
        if let path = credentials?.customEndpoint, !path.isEmpty {
            customPath = URL(fileURLWithPath: path)
            print("[DevinProvider] Using configured file path: \(path)")
        }
        // Check for bookmark data in extraFields
        if let bookmarkBase64 = credentials?.extraFields?["bookmarkData"],
           let data = Data(base64Encoded: bookmarkBase64) {
            bookmarkData = data
            print("[DevinProvider] Found security-scoped bookmark data")
        }

        do {
            let states = try DevinLocalStateReader.loadCachedPlanInfo(customPath: customPath, bookmarkData: bookmarkData)
            // Each fetch produces at most one `lastSessionDate` activity
            // marker, and the underlying SQLite value is overwritten when
            // a new session starts — so without enrichment the heatmap
            // only ever shows the most recent session. Merging in prior
            // snapshots' events lets us accumulate session markers over
            // time (content-deduped, so repeating the same lastSessionDate
            // across many fetches collapses to a single marker).
            let multiUser = states.count > 1
            let merged = mergeSnapshots(states, multiUser: multiUser)
            return enrichEventsWithHistory(merged)
        } catch {
            print("[DevinProvider] Failed to read cached plan info: \(error.localizedDescription)")
            throw error as? ProviderFetchError ?? .parsingError(error.localizedDescription)
        }
    }

    private func mergeSnapshots(_ states: [DevinStateSnapshot], multiUser: Bool) -> QuotaSnapshot {
        guard let first = states.first else {
            return QuotaSnapshot(
                providerID: .devin,
                displayName: "Devin",
                planName: "Unknown",
                windows: [],
                stats: [],
                balances: [],
                signals: [],
                events: [],
                fetchState: .success,
                fetchedAt: Date()
            )
        }
        if states.count == 1 {
            return makeSnapshot(from: first, accountQualifier: nil)
        }
        // Multiple accounts: merge all windows/balances/stats/signals/events.
        //
        // Each account's meters need a label of their own: the period layout
        // and the reset detector both key a window on provider, label, kind
        // and unit, so two "Daily quota" windows would collapse into one row
        // and one reset trail. The qualifier is an ordinal and never anything
        // from `accountIdentityText`. Window labels are stored in the App
        // Group cache the widget reads and in the CloudKit payload, and
        // `QuotaSnapshot` promises those never carry an email or a display
        // name. The ordinal follows the hashed identity rather than the row
        // order, which the reader sorts by payload length, a value that moves
        // as usage digits do; a label that swapped accounts between fetches
        // would read as a reset.
        let ordered = Self.orderedForLabelling(states)
        var allWindows: [QuotaWindow] = []
        var allBalances: [QuotaBalance] = []
        var allStats: [QuotaStat] = []
        var allSignals: [QuotaSignal] = []
        var allEvents: [UsageEvent] = []
        var planNames: [String] = []
        for (index, state) in ordered.enumerated() {
            let snap = makeSnapshot(from: state, accountQualifier: "account \(index + 1)")
            allWindows.append(contentsOf: snap.windows)
            allBalances.append(contentsOf: snap.balances)
            allStats.append(contentsOf: snap.stats)
            allSignals.append(contentsOf: snap.signals)
            allEvents.append(contentsOf: snap.events)
            if let pName = snap.planName, !planNames.contains(pName) {
                planNames.append(pName)
            }
        }
        return QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: planNames.joined(separator: " / "),
            windows: allWindows,
            stats: allStats,
            balances: allBalances,
            signals: allSignals,
            events: allEvents,
            fetchState: .success,
            // Every account is read from the same `state.vscdb`, so they share
            // one cache timestamp. Reporting `Date()` here would have claimed
            // the merged reading was fresh — the single-account path above
            // already reports the editor's last write, and a snapshot that
            // carries a "reading is stale" signal must not also claim it was
            // just fetched.
            fetchedAt: states.compactMap(\.cachedAt).min() ?? Date(),
            // One reading covers every account in the cache, so its identity
            // is the set of them: an account signing in or out changes it,
            // which is what the reset detector needs to restart its trail.
            accountFingerprint: Self.accountFingerprint(for: states)
        )
    }

    /// The stable part of Devin's `"email - Display Name"` identity text,
    /// lowercased, as material for `ProviderAccountFingerprint`. The display
    /// name is left out so a renamed profile does not read as a different
    /// account. This is only ever hashed: the text itself goes into no label,
    /// signal, log line or stored field.
    private static func identityComponent(from accountIdentityText: String?) -> String? {
        guard let text = accountIdentityText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        let address = text.components(separatedBy: " - ").first ?? text
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    /// The hashed identity of every account in `states`, in a fixed order so
    /// the same set of accounts always hashes the same way. Nil when none of
    /// them reports an identity.
    private static func accountFingerprint(for states: [DevinStateSnapshot]) -> String? {
        ProviderAccountFingerprint.make(
            providerID: .devin,
            components: states.compactMap { identityComponent(from: $0.planInfo.accountIdentityText) }.sorted()
        )
    }

    /// Accounts in the order their merged meters are numbered: by hashed
    /// identity, with accounts that report none last in the order they were
    /// read. Stable across fetches of the same account set, unlike the
    /// reader's payload-length ordering.
    private static func orderedForLabelling(_ states: [DevinStateSnapshot]) -> [DevinStateSnapshot] {
        states.enumerated()
            .map { (offset: $0.offset, state: $0.element, fingerprint: accountFingerprint(for: [$0.element])) }
            .sorted { lhs, rhs in
                switch (lhs.fingerprint, rhs.fingerprint) {
                case let (left?, right?) where left != right:
                    return left < right
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    return lhs.offset < rhs.offset
                }
            }
            .map { $0.state }
    }

    /// - Parameter accountQualifier: Set when several accounts share one
    ///   reading, to keep their meters apart ("account 2"); nil for a single
    ///   account, whose labels stay plain. Never derived from the account's
    ///   identity, see `mergeSnapshots`.
    private func makeSnapshot(from state: DevinStateSnapshot, accountQualifier: String?) -> QuotaSnapshot {
        let planInfo = state.planInfo
        let localMetadata = state.localMetadata
        let now = Date()

        func qualified(_ label: String) -> String {
            guard let accountQualifier else { return label }
            return "\(label) (\(accountQualifier))"
        }

        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []
        var stats: [QuotaStat] = []
        var signals: [QuotaSignal] = []

        var dailyUsedPercent: Double? = nil
        var dailyResetDate: Date? = nil

        if let remaining = planInfo.quotaUsage?.dailyRemainingPercent {
            dailyUsedPercent = max(0, 100 - Double(remaining))
            dailyResetDate = planInfo.quotaUsage?.dailyResetAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        } else if let usage = planInfo.usage, usage.messages > 0 {
            dailyUsedPercent = (Double(usage.usedMessages) / Double(usage.messages)) * 100
        }

        // A window whose reset has already passed describes a period that
        // ended: the cache was never refreshed because only the editor writes
        // it. Rendering it as a live meter states something untrue, so it is
        // dropped and reported as stale instead.
        var expiredWindowLabels: [String] = []

        if !planInfo.hideDailyQuota, let used = dailyUsedPercent {
            let resetDate = dailyResetDate ?? Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
            let label = qualified("Daily quota")
            if resetDate > now {
                windows.append(
                    QuotaWindow(
                        label: label,
                        windowKind: .session,
                        used: used,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: "Resets daily"
                    )
                )
            } else {
                expiredWindowLabels.append(label)
            }
        }

        var weeklyUsedPercent: Double? = nil
        var weeklyResetDate: Date? = nil

        if let remaining = planInfo.quotaUsage?.weeklyRemainingPercent {
            weeklyUsedPercent = max(0, 100 - Double(remaining))
            weeklyResetDate = planInfo.quotaUsage?.weeklyResetAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        } else if let usage = planInfo.usage, usage.flowActions > 0 {
            weeklyUsedPercent = (Double(usage.usedFlowActions) / Double(usage.flowActions)) * 100
        }

        if !planInfo.hideWeeklyQuota, let used = weeklyUsedPercent {
            let resetDate = weeklyResetDate ?? Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
            let label = qualified("Weekly quota")
            if resetDate > now {
                windows.append(
                    QuotaWindow(
                        label: label,
                        windowKind: .weekly,
                        used: used,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: "Resets weekly"
                    )
                )
            } else {
                expiredWindowLabels.append(label)
            }
        }

        if let overageBalanceMicros = planInfo.quotaUsage?.overageBalanceMicros {
            // The cache reports tiny negative micro-balances; a negative
            // "balance" reads as credit the user does not have.
            let balance = max(0, Double(overageBalanceMicros) / 1_000_000.0)
            balances.append(
                QuotaBalance(
                    label: qualified("Extra usage balance"),
                    amount: balance,
                    unit: "$",
                    subtitle: "Extra usage balance",
                    resetDate: Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
                )
            )
        }

        if let usage = planInfo.usage {
            stats.append(
                QuotaStat(
                    label: "Messages Allowed",
                    value: Double(usage.messages),
                    unit: "msgs",
                    subtitle: "Plan limit"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Messages Used",
                    value: Double(usage.usedMessages),
                    unit: "msgs",
                    subtitle: "Consumed so far"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Messages Remaining",
                    value: Double(usage.remainingMessages ?? 0),
                    unit: "msgs",
                    subtitle: "Still available"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flow Actions Allowed",
                    value: Double(usage.flowActions),
                    unit: "actions",
                    subtitle: "Plan limit"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flow Actions Used",
                    value: Double(usage.usedFlowActions),
                    unit: "actions",
                    subtitle: "Consumed so far"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flow Actions Remaining",
                    value: Double(usage.remainingFlowActions ?? 0),
                    unit: "actions",
                    subtitle: "Still available"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flex Credits Allowed",
                    value: Double(usage.flexCredits),
                    unit: "credits",
                    subtitle: "Plan limit"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flex Credits Used",
                    value: Double(usage.usedFlexCredits),
                    unit: "credits",
                    subtitle: "Consumed so far"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flex Credits Remaining",
                    value: Double(usage.remainingFlexCredits ?? 0),
                    unit: "credits",
                    subtitle: "Still available"
                )
            )
        }

        if let teamsTier = planInfo.teamsTier {
            stats.append(
                QuotaStat(
                    label: "Team Tier",
                    value: Double(teamsTier),
                    unit: "tier",
                    subtitle: "Plan tier"
                )
            )
        }

        if let spaceCount = localMetadata?.spaceCount {
            stats.append(
                QuotaStat(
                    label: "Workspace Spaces",
                    value: Double(spaceCount),
                    unit: "spaces",
                    subtitle: "Cached cascade/workspace entries"
                )
            )
        }

        if let resourceLinkCount = localMetadata?.resourceLinkCount {
            stats.append(
                QuotaStat(
                    label: "Resource Links",
                    value: Double(resourceLinkCount),
                    unit: "links",
                    subtitle: "Local resources mapped to spaces"
                )
            )
        }

        if let latestSpaceAccessDate = localMetadata?.latestSpaceAccessDate {
            let daysSinceAccess = max(0, Date().timeIntervalSince(latestSpaceAccessDate) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Space Activity Age",
                    value: daysSinceAccess,
                    unit: "days",
                    subtitle: "Since the newest tracked access"
                )
            )
        }

        if let lastSessionDate = localMetadata?.lastSessionDate {
            let daysSinceSession = max(0, Date().timeIntervalSince(lastSessionDate) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Session Age",
                    value: daysSinceSession,
                    unit: "days",
                    subtitle: "Since Devin telemetry last recorded activity"
                )
            )
        }

        // Every Devin signal below describes the *contents* of the cache file,
        // not something observed at this instant. Stamping them with `now` made
        // the snapshot differ on every sync, which changed its CloudKit status
        // hash and pushed a background APNs update to every device — for a
        // reading that had not changed since the last one.
        let observedAt = state.cachedAt ?? now

        if planInfo.hasBillingWritePermissions == true {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Billing write permissions enabled",
                    message: "The local Devin cache reports billing write access is available.",
                    severity: .info,
                    detectedAt: observedAt
                )
            )
        }

        if let gracePeriodStatus = planInfo.gracePeriodStatus, gracePeriodStatus != 0 {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Grace period state \(gracePeriodStatus)",
                    message: "The local cache reports a non-zero grace period status.",
                    severity: .info,
                    detectedAt: observedAt
                )
            )
        }

        if !expiredWindowLabels.isEmpty {
            let names = expiredWindowLabels.joined(separator: " and ")
            let age = state.cachedAt.map { cachedAt -> String in
                let days = Calendar.current.dateComponents([.day], from: cachedAt, to: now).day ?? 0
                return days > 0 ? " The cache was last written \(days) day\(days == 1 ? "" : "s") ago." : ""
            } ?? ""
            signals.append(
                QuotaSignal(
                    kind: .scheduledReset,
                    title: "Devin quota reading is stale",
                    message: "\(names) covered a period that has already reset, so \(expiredWindowLabels.count == 1 ? "it is" : "they are") hidden rather than shown as current.\(age) Only the Devin app refreshes this cache — open it, or reopen its settings panel, to update.",
                    severity: .warning,
                    detectedAt: observedAt
                )
            )
        }

        var events: [UsageEvent] = []
        if let lastSessionDate = localMetadata?.lastSessionDate {
            events.append(UsageEvent(timestamp: lastSessionDate, type: .activity))
        }

        return QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: planInfo.planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            fetchState: .success,
            // The data is only as fresh as the editor's last write, so report
            // that rather than the moment this snapshot was assembled.
            fetchedAt: state.cachedAt ?? now,
            accountFingerprint: Self.accountFingerprint(for: [state])
        )
    }
}

private enum DevinLocalStateReader {
    static func loadCachedPlanInfo(customPath: URL? = nil, bookmarkData: Data? = nil) throws -> [DevinStateSnapshot] {
        print("[DevinLocalStateReader] Searching for state.vscdb...")

        // If we have bookmark data, resolve it first (this gives us sandbox access)
        if let bookmarkData = bookmarkData {
            print("[DevinLocalStateReader] Resolving security-scoped bookmark...")
            do {
                let resolvedURL = try resolveSecurityScopedURL(from: bookmarkData)
                print("[DevinLocalStateReader] Resolved bookmark to: \(resolvedURL.path)")

                // Start accessing the security-scoped resource
                let accessGranted = resolvedURL.startAccessingSecurityScopedResource()
                defer {
                    if accessGranted {
                        resolvedURL.stopAccessingSecurityScopedResource()
                        print("[DevinLocalStateReader] Stopped accessing security-scoped resource")
                    }
                }

                if accessGranted {
                    print("[DevinLocalStateReader] Security-scoped access granted")
                    let bookmarkLoadURL = resolvedDatabaseURL(
                        bookmarkURL: resolvedURL,
                        customPath: customPath
                    )
                    let states = try loadAllCachedPlanInfos(from: bookmarkLoadURL)
                    if !states.isEmpty {
                        print("[DevinLocalStateReader] Successfully loaded \(states.count) account(s) from bookmark")
                        return states
                    }
                } else {
                    print("[DevinLocalStateReader] Failed to get security-scoped access")
                }
            } catch {
                print("[DevinLocalStateReader] Failed to resolve bookmark: \(error)")
            }
        }

        // If user provided a custom path, try that next
        if let customPath = customPath {
            print("[DevinLocalStateReader] Trying user-provided path: \(customPath.path)")
            print("[DevinLocalStateReader] Exists: \(FileManager.default.fileExists(atPath: customPath.path))")
            print("[DevinLocalStateReader] Readable: \(FileManager.default.isReadableFile(atPath: customPath.path))")

            let states = try loadAllCachedPlanInfos(from: customPath)
            if !states.isEmpty {
                print("[DevinLocalStateReader] Successfully loaded \(states.count) account(s) from user-provided path")
                return states
            }
            print("[DevinLocalStateReader] Failed to load from user-provided path")
        }

        // There used to be an auto-discovery fallback here that reconstructed
        // the real home directory by stripping "/Library/Containers/" out of
        // NSHomeDirectory() and then opened Devin's state.vscdb directly.
        //
        // It could never work: the app is sandboxed, so the open failed every
        // time and the reader fell through to notConfigured anyway. What it did
        // leave behind was worse than useless — the reconstructed paths and the
        // "Library/Application Support/Devin/User/globalStorage/state.vscdb"
        // literals were compiled into the shipped binary, where anyone running
        // `strings` over it would find an app that says it only reads other
        // apps' state through a user-granted picker apparently probing for one
        // unconditionally. Dead code is not free when it contradicts the privacy
        // promise. Reading Devin's state now requires the bookmark or an
        // explicit path, both of which the user grants.
        print("[DevinLocalStateReader] No granted Devin state database; not configured")
        throw ProviderFetchError.notConfigured
    }

    private static func resolvedDatabaseURL(bookmarkURL: URL, customPath: URL?) -> URL {
        if isDirectory(bookmarkURL), let customPath {
            return customPath
        }
        return bookmarkURL
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }

    private static func loadAllCachedPlanInfos(from url: URL) throws -> [DevinStateSnapshot] {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            print("[DevinLocalStateReader] File not readable: \(url.path)")
            return []
        }

        let cachedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date

        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let db else {
            print("[DevinLocalStateReader] Failed to open DB: \(result)")
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }

        // First try to get all per-user reactSettings entries (new Devin format)
        let reactQuery = """
        SELECT value FROM ItemTable
        WHERE key LIKE '%reactSettings.cachedPlanInfoData:user-%'
        ORDER BY LENGTH(value) DESC;
        """
        var snapshots = try decodeAllRows(db: db, query: reactQuery)
        if !snapshots.isEmpty {
            print("[DevinLocalStateReader] Found \(snapshots.count) reactSettings user account(s)")
            // Load shared local metadata once
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        // Fallback: try legacy keys
        let legacyQuery = """
        SELECT value FROM ItemTable 
        WHERE key IN ('devin.settings.cachedPlanInfo', 'windsurf.settings.cachedPlanInfo', 'codeium.settings.cachedPlanInfo', 'cachedPlanInfo')
        OR key LIKE '%PlanInfo%' 
        ORDER BY CASE 
            WHEN key LIKE 'devin.%' THEN 1 
            WHEN key LIKE 'windsurf.%' THEN 2 
            WHEN key LIKE 'codeium.%' THEN 3 
            ELSE 4 
        END
        LIMIT 1;
        """
        snapshots = try decodeAllRows(db: db, query: legacyQuery)
        if !snapshots.isEmpty {
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        print("[DevinLocalStateReader] No plan info rows found")
        return []
    }

    private static func decodeAllRows(db: OpaquePointer, query: String) throws -> [DevinCachedPlanInfo] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            print("[DevinLocalStateReader] Failed to prepare statement")
            return []
        }
        defer { sqlite3_finalize(statement) }

        var results: [DevinCachedPlanInfo] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let textPointer = sqlite3_column_text(statement, 0) else {
                print("[DevinLocalStateReader] No text in column, skipping row")
                continue
            }
            let jsonString = String(cString: textPointer)
            // The row carries the account's email and display name, so only
            // its size is logged, never its contents.
            print("[DevinLocalStateReader] Got JSON row (\(jsonString.utf8.count) bytes)")

            guard let data = jsonString.data(using: .utf8) else {
                print("[DevinLocalStateReader] Failed to convert to data, skipping row")
                continue
            }
            do {
                let planInfo = try JSONDecoder().decode(DevinCachedPlanInfo.self, from: data)
                print("[DevinLocalStateReader] Successfully decoded plan: \(planInfo.planName) (account identity \(planInfo.accountIdentityText == nil ? "absent" : "present"))")
                results.append(planInfo)
            } catch {
                print("[DevinLocalStateReader] JSON decode error for row: \(error)")
            }
        }
        return results
    }

    private static func loadLocalMetadata(from db: OpaquePointer) throws -> DevinLocalMetadata {
        let spaceMetadata = try loadJSONDictionary(from: db, keys: ["devinSpace.metadata", "windsurfSpace.metadata"])
        let resourceToSpace = try loadJSONObject(from: db, keys: ["devinSpace.resourceToSpace", "windsurfSpace.resourceToSpace"])
        let lastSessionDate = try loadDate(from: db, key: "telemetry.lastSessionDate")

        let latestSpaceAccessDate = spaceMetadata?.values
            .compactMap { $0["lastAccessed"] as? Double }
            .map { Date(timeIntervalSince1970: $0 / 1000) }
            .max()

        return DevinLocalMetadata(
            spaceCount: spaceMetadata?.count,
            resourceLinkCount: resourceToSpace?.count,
            latestSpaceAccessDate: latestSpaceAccessDate,
            lastSessionDate: lastSessionDate
        )
    }

    private static func loadJSONObject(from db: OpaquePointer, keys: [String]) throws -> [String: Any]? {
        guard let text = try loadTextValue(from: db, keys: keys),
              let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func loadJSONDictionary(from db: OpaquePointer, keys: [String]) throws -> [String: [String: Any]]? {
        guard let object = try loadJSONObject(from: db, keys: keys) else {
            return nil
        }

        var result: [String: [String: Any]] = [:]
        for (key, value) in object {
            if let nested = value as? [String: Any] {
                result[key] = nested
            }
        }
        return result
    }

    private static func loadTextValue(from db: OpaquePointer, key: String) throws -> String? {
        return try loadTextValue(from: db, keys: [key])
    }

    private static func loadTextValue(from db: OpaquePointer, keys: [String]) throws -> String? {
        let placeholders = keys.map { _ in "?" }.joined(separator: ", ")
        let caseClauses = keys.enumerated().map { "WHEN key = ? THEN \($0.offset)" }.joined(separator: " ")
        let query = "SELECT value FROM ItemTable WHERE key IN (\(placeholders)) ORDER BY CASE \(caseClauses) ELSE \(keys.count) END LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ProviderFetchError.parsingError("Failed to prepare Devin metadata query.")
        }
        defer { sqlite3_finalize(statement) }

        let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var bindIndex: Int32 = 1
        
        // Bind for the IN clause
        for key in keys {
            _ = key.withCString { cString in
                sqlite3_bind_text(statement, bindIndex, cString, -1, transientDestructor)
            }
            bindIndex += 1
        }
        
        // Bind for the ORDER BY CASE clause
        for key in keys {
            _ = key.withCString { cString in
                sqlite3_bind_text(statement, bindIndex, cString, -1, transientDestructor)
            }
            bindIndex += 1
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }

        guard let textPointer = sqlite3_column_text(statement, 0) else {
            return nil
        }

        return String(cString: textPointer)
    }

    private static func loadDate(from db: OpaquePointer, key: String) throws -> Date? {
        guard let text = try loadTextValue(from: db, key: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    private static func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
        #if os(macOS)
        var isStale = false
        return try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        )
        #else
        throw ProviderFetchError.notConfigured
        #endif
    }
}

private struct DevinCachedPlanInfo: Decodable {
    let planName: String
    let startTimestamp: Int
    let endTimestamp: Int
    let usage: DevinUsageSummary?
    let quotaUsage: DevinQuotaUsage?
    let hasBillingWritePermissions: Bool?
    let gracePeriodStatus: Int?
    let teamsTier: Int?
    let hideDailyQuota: Bool
    let hideWeeklyQuota: Bool
    let accountIdentityText: String?

    enum CodingKeys: String, CodingKey {
        case planName
        case startTimestamp
        case endTimestamp
        case usage
        case quotaUsage
        case hasBillingWritePermissions
        case gracePeriodStatus
        case teamsTier
        case hideDailyQuota
        case hideWeeklyQuota
        case accountIdentityText
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planName = (try? container.decodeIfPresent(String.self, forKey: .planName)) ?? "Unknown"
        startTimestamp = (try? container.decodeIfPresent(Int.self, forKey: .startTimestamp)) ?? 0
        endTimestamp = (try? container.decodeIfPresent(Int.self, forKey: .endTimestamp)) ?? 0
        hasBillingWritePermissions = try? container.decodeIfPresent(Bool.self, forKey: .hasBillingWritePermissions)
        gracePeriodStatus = try? container.decodeIfPresent(Int.self, forKey: .gracePeriodStatus)
        teamsTier = try? container.decodeIfPresent(Int.self, forKey: .teamsTier)
        accountIdentityText = try? container.decodeIfPresent(String.self, forKey: .accountIdentityText)
        hideDailyQuota = (try? container.decodeIfPresent(Bool.self, forKey: .hideDailyQuota)) ?? false
        hideWeeklyQuota = (try? container.decodeIfPresent(Bool.self, forKey: .hideWeeklyQuota)) ?? false
        
        if let qUsage = try? container.decodeIfPresent(DevinQuotaUsage.self, forKey: .quotaUsage) {
            quotaUsage = qUsage
        } else {
            quotaUsage = try? DevinQuotaUsage(from: decoder)
        }
        
        if let u = try? container.decodeIfPresent(DevinUsageSummary.self, forKey: .usage) {
            usage = u
        } else {
            usage = try? DevinUsageSummary(from: decoder)
        }
    }
}

private struct DevinStateSnapshot {
    let planInfo: DevinCachedPlanInfo
    let localMetadata: DevinLocalMetadata?
    /// When the editor last wrote `state.vscdb`. Only the Devin/Windsurf
    /// editor refreshes this cache — on launch, and when its settings panel is
    /// reopened — so this, not the read time, is how fresh the numbers are.
    let cachedAt: Date?

    init(
        planInfo: DevinCachedPlanInfo,
        localMetadata: DevinLocalMetadata?,
        cachedAt: Date? = nil
    ) {
        self.planInfo = planInfo
        self.localMetadata = localMetadata
        self.cachedAt = cachedAt
    }
}

private struct DevinLocalMetadata {
    let spaceCount: Int?
    let resourceLinkCount: Int?
    let latestSpaceAccessDate: Date?
    let lastSessionDate: Date?
}

private struct DevinUsageSummary: Decodable {
    let duration: Int
    let messages: Int
    let flowActions: Int
    let flexCredits: Int
    let usedMessages: Int
    let usedFlowActions: Int
    let usedFlexCredits: Int
    let remainingMessages: Int?
    let remainingFlowActions: Int?
    let remainingFlexCredits: Int?
}

private struct DevinQuotaUsage: Decodable {
    let dailyRemainingPercent: Int?
    let weeklyRemainingPercent: Int?
    let overageBalanceMicros: Int?
    let dailyResetAtUnix: Int?
    let weeklyResetAtUnix: Int?

    enum CodingKeys: String, CodingKey {
        case dailyRemainingPercent = "dailyRemainingPercent"
        case weeklyRemainingPercent = "weeklyRemainingPercent"
        case overageBalanceMicros = "overageBalanceMicros"
        case dailyResetAtUnix = "dailyResetAtUnix"
        case weeklyResetAtUnix = "weeklyResetAtUnix"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Try camelCase first, fallback to snake_case equivalent manually if needed
        // (If the JSON happens to use snake_case keys in newer builds)
        if let val = try? container.decodeIfPresent(Int.self, forKey: .dailyRemainingPercent) { dailyRemainingPercent = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            dailyRemainingPercent = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "daily_remaining_percent")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .weeklyRemainingPercent) { weeklyRemainingPercent = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            weeklyRemainingPercent = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "weekly_remaining_percent")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .overageBalanceMicros) { overageBalanceMicros = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            overageBalanceMicros = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "overage_balance_micros")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .dailyResetAtUnix) { dailyResetAtUnix = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            dailyResetAtUnix = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "daily_reset_at_unix")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .weeklyResetAtUnix) { weeklyResetAtUnix = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            weeklyResetAtUnix = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "weekly_reset_at_unix")!)
        }
    }
}

private struct DynamicKey: CodingKey {
    var stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { return nil }
    init?(intValue: Int) { return nil }
}

private struct CursorLocalStateSnapshot {
    let accessToken: String?
    let cachedEmail: String?
    let membershipType: String?
    let signUpType: String?
    let authSubject: String?
    let sessionExpiry: Date?
    let uniqueCursorUserID: String?
    let aiTrackingDayCount30d: Int
    let composerSuggestedLines30d: Int
    let composerAcceptedLines30d: Int
    let tabSuggestedLines30d: Int
    let tabAcceptedLines30d: Int
    let dailyStats: [CursorDailyStat]
    let recentCommit: CursorRecentCommitMetadata?
}

private struct CursorDailyStat {
    let date: Date
    let tabSuggestedLines: Int
    let tabAcceptedLines: Int
    let composerSuggestedLines: Int
    let composerAcceptedLines: Int

    var numRequests: Double {
        Double(tabSuggestedLines + composerSuggestedLines)
    }

    init?(json: [String: Any]) {
        guard let rawDate = json["date"] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: rawDate) else { return nil }

        self.date = date
        self.tabSuggestedLines = CursorRecentCommitMetadata.intValue(json["tabSuggestedLines"])
        self.tabAcceptedLines = CursorRecentCommitMetadata.intValue(json["tabAcceptedLines"])
        self.composerSuggestedLines = CursorRecentCommitMetadata.intValue(json["composerSuggestedLines"])
        self.composerAcceptedLines = CursorRecentCommitMetadata.intValue(json["composerAcceptedLines"])
    }
}

private struct CursorRecentCommitMetadata {
    let aiPercentage: Double?

    init?(json: [String: Any]) {
        self.aiPercentage = CursorRecentCommitMetadata.doubleValue(json["aiPercentage"])
        if aiPercentage == nil {
            return nil
        }
    }

    static func intValue(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String, let parsed = Int(value) { return parsed }
        return 0
    }

    static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}

// MARK: - Cursor Provider Client

/// Reads a Cursor web session cookie or local state token and fetches usage.
/// The unified subscription has its own card; legacy Cursor and Grok keep
/// their identities and credentials. All reads use the connected Cursor seat.
public struct XSubscriptionProviderClient: ProviderClient {
    public let providerID: ProviderID = .x
    private let client: CursorProviderClient

    public init(session: URLSession = .shared) {
        client = CursorProviderClient(session: session, providerID: .x)
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard credentials != nil else { throw ProviderFetchError.notConfigured }
        return try await client.fetchSnapshot(credentials: credentials)
    }
}

public struct CursorProviderClient: ProviderClient {
    public let providerID: ProviderID

    private let session: URLSession
    private let decoder = JSONDecoder()
    private let cursorUsageAuthRequirementMessage = "Cursor live usage needs a real web session cookie or dashboard-auth token. The local editor DB can still provide cached metadata."

    public init(session: URLSession = .shared) {
        self.session = session
        self.providerID = .cursor
    }

    fileprivate init(session: URLSession, providerID: ProviderID) {
        self.session = session
        self.providerID = providerID
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        print("[CursorProvider] Starting fetch...")
        // An explicitly imported session owns this account. Do not replace it
        // with the ambient editor token or attach another account's metadata.
        let hasExplicitSession = credentials?.extraFields?["cursorCookieHeader"]?.isEmpty == false
            || credentials?.extraFields?["cursorAuthMode"] == "cookie"
            || credentials?.extraFields?["cursorAuthMode"] == "bearer"
            || (credentials?.normalizedAccessToken?.isEmpty == false
                && credentials?.extraFields?["cursorAuthMode"] != "localState")
        let localState = hasExplicitSession && credentials?.normalizedCustomEndpoint == nil
            ? nil : try? await loadLocalStateSnapshot(credentials: credentials)
        let auth = try await getAuthMaterial(credentials: credentials, localState: localState)

        let dashboardAuth: AuthMaterial?
        if case .localMetadataOnly = auth {
            dashboardAuth = localState?.accessToken.flatMap { $0.isEmpty ? nil : .bearer($0) }
        } else {
            dashboardAuth = auth
        }
        if let dashboardAuth {
            do {
                let modern = try await fetchModernCursorUsage(auth: dashboardAuth, localState: localState)
                print("[CursorProvider] Modern usage endpoint succeeded")
                return modern
            } catch {
                if providerID == .x { throw error }
                print("[CursorProvider] Modern usage endpoint failed (\(error.localizedDescription)) — falling back to legacy path")
            }
        }

        if providerID == .x { throw ProviderFetchError.notConfigured }

        if case .localMetadataOnly = auth {
            return cursorLocalMetadataSnapshot(
                localState: localState,
                now: Date(),
                authNote: cursorUsageAuthRequirementMessage
            )
        }

        print("[CursorProvider] Got auth material, making API call...")

        // Cursor API endpoint for usage
        let url = URL(string: "https://cursor.com/api/usage")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch auth {
        case .cookie(let cookieHeader):
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            request.setValue("https://cursor.com", forHTTPHeaderField: "Referer")
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .localMetadataOnly:
            break
        }

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: NSError(domain: "CursorProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]))
        }

        print("[CursorProvider] HTTP status: \(httpResponse.statusCode)")

        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                if localState != nil {
                    return cursorLocalMetadataSnapshot(
                        localState: localState,
                        now: Date(),
                        authNote: cursorUsageAuthRequirementMessage
                    )
                }

                throw ProviderFetchError.parsingError(
                    cursorUsageAuthRequirementMessage
                )
            }
            throw ProviderFetchError.networkError(underlying: NSError(domain: "CursorProvider", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"]))
        }

        return try parseUsageResponse(data: data, localState: localState)
    }

    /// Read the same three dashboard surfaces used by Cursor's Plan & Usage
    /// view. Billing dates and included-usage reset dates are distinct.
    /// These private Connect-RPC schemas come from the shipped Cursor client.
    private func fetchModernCursorUsage(
        auth: AuthMaterial,
        localState: CursorLocalStateSnapshot?
    ) async throws -> QuotaSnapshot {
        async let usageData = fetchCursorDashboardData(method: "GetCurrentPeriodUsage", auth: auth)
        async let planData = try? fetchCursorDashboardData(method: "GetPlanInfo", auth: auth)
        async let botData = try? fetchCursorDashboardData(method: "GetSandUsageStatus", auth: auth)

        var usageError: Error?
        let usage: [String: Any]
        do {
            usage = try JSONSerialization.jsonObject(with: try await usageData) as? [String: Any] ?? [:]
        } catch {
            usage = [:]
            usageError = error
        }
        let plan = await planData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let bot = await botData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        do {
            return try parseModernCursorUsage(json: usage, plan: plan, bot: bot, localState: localState)
        } catch {
            if let usageError, usage.isEmpty, plan == nil, bot == nil { throw usageError }
            throw error
        }
    }

    private func fetchCursorDashboardData(method: String, auth: AuthMaterial) async throws -> Data {
        guard let url = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/\(method)") else {
            throw ProviderFetchError.networkError(underlying: URLError(.badURL))
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        switch auth {
        case .bearer(let accessToken):
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        case .cookie(let header):
            // The web cookie wraps the same bearer used by the editor's
            // Connect client: user-id::access-token (often URL encoded).
            let sessionCookie = header.split(separator: ";").compactMap { part -> String? in
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2,
                      pair[0].trimmingCharacters(in: .whitespaces) == "WorkosCursorSessionToken" else { return nil }
                return pair[1].removingPercentEncoding ?? pair[1]
            }.first
            if let sessionCookie, let separator = sessionCookie.range(of: "::"),
               !sessionCookie[separator.upperBound...].isEmpty {
                request.setValue("Bearer \(sessionCookie[separator.upperBound...])", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
            request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            request.setValue("https://cursor.com/", forHTTPHeaderField: "Referer")
        case .localMetadataOnly:
            throw ProviderFetchError.notConfigured
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 { throw ProviderFetchError.invalidCredential }
            if http.statusCode == 429 { throw ProviderFetchError.rateLimited }
            throw ProviderFetchError.parsingError("Cursor dashboard usage HTTP \(http.statusCode)")
        }
        return data
    }

    private func parseModernCursorUsage(
        json: [String: Any],
        plan: [String: Any]?,
        bot: [String: Any]?,
        localState: CursorLocalStateSnapshot?
    ) throws -> QuotaSnapshot {
        func number(_ value: Any?) -> Double? {
            let result = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
            return result.flatMap { $0.isFinite ? $0 : nil }
        }
        func date(_ value: Any?) -> Date? {
            if let string = value as? String, let date = ISO8601Timestamp.date(from: string) { return date }
            if let timestamp = value as? [String: Any], let seconds = number(timestamp["seconds"]) {
                return Date(timeIntervalSince1970: seconds + (number(timestamp["nanos"]) ?? 0) / 1_000_000_000)
            }
            return number(value).map { Date(timeIntervalSince1970: $0 / 1000) }
        }

        let planUsage = json["planUsage"] as? [String: Any] ?? [:]
        let planInfo = plan?["planInfo"] as? [String: Any] ?? [:]
        let includedPeriod = (planInfo["includedUsagePeriod"] as? String)?.uppercased()
        let hasWeeklyIncludedPeriod = number(planInfo["includedUsagePeriod"]) == 2
            || includedPeriod == "WEEKLY" || includedPeriod == "INCLUDED_USAGE_PERIOD_WEEKLY"
        // Newly created weekly subscriptions need not have merged old accounts.
        // An explicit weekly plan period also identifies the shared allowance.
        let isUnified = plan?["isMerged"] as? Bool == true || bot?["isUnified"] as? Bool == true
            || hasWeeklyIncludedPeriod
        let planName = cursorPlanName(
            from: planInfo["planName"] as? String ?? bot?["cursorPlanName"] as? String,
            localMembershipType: localState?.membershipType
        )
        let supplemental = cursorSupplementalContent(localState: localState, now: Date())

        if providerID == .x && !isUnified {
            throw ProviderFetchError.parsingError("This session does not report a unified X Subscription. Connect the Cursor account in your X Subscription; legacy plans remain under Cursor and Grok.")
        }
        if providerID == .x, bot?["includedLimitZero"] as? Bool == true,
           (number(planUsage["limit"]) ?? 0) <= 0 {
            throw ProviderFetchError.parsingError("This X Subscription seat reports no included weekly allowance.")
        }
        if providerID == .cursor && isUnified {
            return QuotaSnapshot(
                providerID: .cursor, displayName: "Cursor", planName: planName,
                windows: [], stats: supplemental.stats,
                signals: supplemental.signals + [QuotaSignal(
                    kind: .unexpectedRecovery, title: "Shared allowance is under X",
                    message: "This account uses The X Subscription. Connect X in Providers to track the weekly pool shared by Cursor, Grok and Grok Bot.",
                    severity: .info, announcementEligible: false
                )],
                events: cursorActivityEvents(from: localState), fetchState: .success, fetchedAt: Date()
            )
        }

        let billingResetDate = date(json["billingCycleEnd"] ?? planInfo["billingCycleEnd"])
        let resetDate = isUnified
            ? date(planInfo["includedUsageResetsAt"]) ?? date(bot?["nextResetTimestampUtc"])
            : billingResetDate
        let totalPercent: Double?
        if let limit = number(planUsage["limit"]), limit > 0,
           let used = number(planUsage["includedSpend"]), used >= 0 {
            totalPercent = min(100, max(0, used / limit * 100))
        } else {
            totalPercent = number(planUsage["totalPercentUsed"])
                ?? (isUnified && bot?["isUnified"] as? Bool == true ? number(bot?["usagePercent"]) : nil)
        }

        var windows: [QuotaWindow] = []

        if let total = totalPercent, total >= 0 {
            windows.append(
                QuotaWindow(
                    label: isUnified ? "Shared Weekly" : "Included in \(planName)",
                    windowKind: isUnified ? .weekly : .monthly,
                    used: total,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: isUnified ? "Shared by Cursor, Grok and Grok Bot" : "Total plan usage this cycle"
                )
            )
        }
        if !isUnified, let auto = number(planUsage["autoPercentUsed"]) {
            windows.append(
                QuotaWindow(
                    label: "Auto + Composer",
                    windowKind: .monthly,
                    used: auto,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: "Agent / Composer usage"
                )
            )
        }
        if !isUnified, let api = number(planUsage["apiPercentUsed"]) {
            windows.append(
                QuotaWindow(
                    label: "API",
                    windowKind: .monthly,
                    used: api,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: "API model usage"
                )
            )
        }

        // A legacy Bot grant is a separate weekly meter on the Cursor account.
        // Unified Bot usage is already in the X pool and must not be duplicated.
        if !isUnified, let used = number(bot?["usagePercent"]), used >= 0,
           bot?["includedLimitZero"] as? Bool != true {
            windows.append(QuotaWindow(
                label: "Grok Bot Weekly", windowKind: .weekly,
                used: used, total: 100, resetDate: date(bot?["nextResetTimestampUtc"]), unit: "%",
                subtitle: "Legacy Grok Bot allowance billed through Cursor"
            ))
        }

        // Paid additional usage keeps its monthly billing reset even when the
        // included pool resets weekly. Amounts from this surface are cents.
        var balances: [QuotaBalance] = []
        if let spend = json["spendLimitUsage"] as? [String: Any] {
            let individualLimit = number(spend["individualLimit"]) ?? 0
            let individualRemaining = number(spend["individualRemaining"]) ?? 0
            if individualLimit > 0 {
                let usedCents = max(0, individualLimit - individualRemaining)
                balances.append(
                    QuotaBalance(
                        label: isUnified ? "Additional Usage Budget" : "On-Demand Spend",
                        amount: individualRemaining / 100.0,
                        unit: "USD",
                        subtitle: "\((usedCents / 100).compactString) of \((individualLimit / 100).compactString) USD on-demand used",
                        resetDate: billingResetDate
                    )
                )
            }
        }

        guard !windows.isEmpty else {
            throw ProviderFetchError.parsingError("The dashboard did not report a measured usage percentage. Refresh the connected session and try again.")
        }

        let events = cursorActivityEvents(from: localState)

        return QuotaSnapshot(
            providerID: providerID,
            displayName: providerID.displayName,
            planName: planName,
            windows: windows,
            stats: providerID == .x ? [] : supplemental.stats,
            balances: balances,
            signals: supplemental.signals,
            events: providerID == .x ? [] : events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: Date()
        )
    }

    private enum AuthMaterial {
        case cookie(String)
        case bearer(String)
        case localMetadataOnly
    }

    private func getAuthMaterial(credentials: ProviderCredential?, localState: CursorLocalStateSnapshot?) async throws -> AuthMaterial {
        // Prefer an explicit web-session cookie imported from an in-app sign-in flow.
        if credentials?.extraFields?["cursorAuthMode"] == "cookie" {
            if let cookieHeader = credentials?.extraFields?["cursorCookieHeader"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !cookieHeader.isEmpty {
                return .cookie(cookieHeader)
            }

            if let cookieHeader = credentials?.normalizedAccessToken {
                return .cookie(cookieHeader)
            }
        }

        if let cookieHeader = credentials?.extraFields?["cursorCookieHeader"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !cookieHeader.isEmpty {
            return .cookie(cookieHeader)
        }

        if credentials?.extraFields?["cursorAuthMode"] == "bearer",
           let token = credentials?.normalizedAccessToken,
           !token.isEmpty {
            return .bearer(token)
        }

        if let token = credentials?.normalizedAccessToken,
           !token.isEmpty,
           !shouldTreatCredentialTokenAsLocalMetadataOnly(token, credentials: credentials) {
            return .bearer(token)
        }

        if localState != nil {
            return .localMetadataOnly
        }

        throw ProviderFetchError.notConfigured
    }

    #if os(macOS)
    private func loadLocalStateSnapshot(credentials: ProviderCredential?) async throws -> CursorLocalStateSnapshot? {
        var bookmarkData: Data?
        if let bookmarkBase64 = credentials?.extraFields?["bookmarkData"],
           let data = Data(base64Encoded: bookmarkBase64) {
            bookmarkData = data
        }

        return try readLocalStateSnapshot(
            bookmarkData: bookmarkData,
            customPath: credentials?.normalizedCustomEndpoint
        )
    }

    private func shouldTreatCredentialTokenAsLocalMetadataOnly(
        _ token: String,
        credentials: ProviderCredential?
    ) -> Bool {
        if credentials?.extraFields?["cursorAuthMode"] == "localState" {
            return true
        }

        guard looksLikeJWT(token) else { return false }

        let hasLocalStatePath = credentials?.normalizedCustomEndpoint?.hasSuffix("state.vscdb") == true
        let hasBookmark = credentials?.extraFields?["bookmarkData"]?.isEmpty == false
        let hasExplicitWebCredential = credentials?.extraFields?["cursorCookieHeader"]?.isEmpty == false
            || credentials?.extraFields?["cursorAuthMode"] == "cookie"
            || credentials?.extraFields?["cursorAuthMode"] == "bearer"

        return (hasLocalStatePath || hasBookmark) && !hasExplicitWebCredential
    }

    private func looksLikeJWT(_ token: String) -> Bool {
        token.split(separator: ".").count == 3
    }

    private func readLocalStateSnapshot(
        bookmarkData: Data? = nil,
        customPath: String? = nil
    ) throws -> CursorLocalStateSnapshot? {
        let context = cursorStateAccessContext(bookmarkData: bookmarkData, customPath: customPath)
        let stateDBURL = context.stateDBURL

        let isAccessing = (context.accessScopeURL ?? stateDBURL).startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                (context.accessScopeURL ?? stateDBURL).stopAccessingSecurityScopedResource()
            }
        }

        guard FileManager.default.isReadableFile(atPath: stateDBURL.path) else {
            return nil
        }

        guard let db = openCursorSnapshotDatabase(at: stateDBURL) else {
            return nil
        }
        defer { sqlite3_close(db) }

        let accessToken = readCursorStateValue(from: db, key: "cursorAuth/accessToken")
        let refreshToken = readCursorStateValue(from: db, key: "cursorAuth/refreshToken")
        let cachedEmail = readCursorStateValue(from: db, key: "cursorAuth/cachedEmail")
        let membershipType = readCursorStateValue(from: db, key: "cursorAuth/stripeMembershipType")
            ?? readCursorStateValue(from: db, key: "cursorAuth/cachedMembershipType")
        let signUpType = readCursorStateValue(from: db, key: "cursorAuth/cachedSignUpType")

        let jwtPayload = decodeJWTPayload(accessToken ?? refreshToken)
        let sessionExpiry = cursorSessionExpiry(from: jwtPayload)
        let authSubject = jwtPayload?["sub"] as? String

        let uniqueCursorUserID: String?
        if let rawAlwaysLocal = readCursorStateValue(from: db, key: "anysphere.cursor-always-local"),
           let data = rawAlwaysLocal.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            uniqueCursorUserID = json["unique_cpp_user_id"] as? String
        } else {
            uniqueCursorUserID = nil
        }

        let dailyStats = readCursorDailyStats(from: db)
        let now = Date()
        let monthStart = Calendar.current.date(byAdding: .day, value: -30, to: now) ?? now
        let recentStats = dailyStats.filter { $0.date >= monthStart }

        let recentCommit: CursorRecentCommitMetadata?
        if let rawRecentCommit = readCursorStateValue(from: db, key: "aiCodeTracking.recentCommit"),
           let data = rawRecentCommit.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            recentCommit = CursorRecentCommitMetadata(json: json)
        } else {
            recentCommit = nil
        }

        if accessToken == nil,
           cachedEmail == nil,
           membershipType == nil,
           dailyStats.isEmpty,
           recentCommit == nil,
           uniqueCursorUserID == nil {
            return nil
        }

        return CursorLocalStateSnapshot(
            accessToken: accessToken,
            cachedEmail: cachedEmail,
            membershipType: membershipType,
            signUpType: signUpType,
            authSubject: authSubject,
            sessionExpiry: sessionExpiry,
            uniqueCursorUserID: uniqueCursorUserID,
            aiTrackingDayCount30d: recentStats.count,
            composerSuggestedLines30d: recentStats.reduce(0) { $0 + $1.composerSuggestedLines },
            composerAcceptedLines30d: recentStats.reduce(0) { $0 + $1.composerAcceptedLines },
            tabSuggestedLines30d: recentStats.reduce(0) { $0 + $1.tabSuggestedLines },
            tabAcceptedLines30d: recentStats.reduce(0) { $0 + $1.tabAcceptedLines },
            dailyStats: dailyStats,
            recentCommit: recentCommit
        )
    }

    private func readCursorDailyStats(from db: OpaquePointer) -> [CursorDailyStat] {
        let query = """
        SELECT value
        FROM ItemTable
        WHERE key LIKE 'aiCodeTracking.dailyStats.%'
        ORDER BY key ASC;
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return []
        }
        defer { sqlite3_finalize(statement) }

        var stats: [CursorDailyStat] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let textPointer = sqlite3_column_text(statement, 0) else { continue }
            let rawValue = String(cString: textPointer)
            guard let data = rawValue.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let stat = CursorDailyStat(json: json) else {
                continue
            }
            stats.append(stat)
        }

        return stats
    }

    private func readCursorStateValue(from db: OpaquePointer, key: String) -> String? {
        let query = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = key.withCString { cString in
            sqlite3_bind_text(statement, 1, cString, -1, transientDestructor)
        }

        guard sqlite3_step(statement) == SQLITE_ROW,
              let textPointer = sqlite3_column_text(statement, 0) else {
            return nil
        }

        return String(cString: textPointer)
    }

    private func decodeJWTPayload(_ token: String?) -> [String: Any]? {
        guard let token else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }

        var payload = String(parts[1])
        let remainder = payload.count % 4
        if remainder != 0 {
            payload.append(String(repeating: "=", count: 4 - remainder))
        }

        let normalized = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        guard let data = Data(base64Encoded: normalized),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        return json
    }

    private func cursorSessionExpiry(from payload: [String: Any]?) -> Date? {
        if let exp = payload?["exp"] as? Double {
            return Date(timeIntervalSince1970: exp)
        }
        if let exp = payload?["exp"] as? Int {
            return Date(timeIntervalSince1970: Double(exp))
        }
        if let exp = payload?["exp"] as? NSNumber {
            return Date(timeIntervalSince1970: exp.doubleValue)
        }
        return nil
    }

    private func cursorStateAccessContext(
        bookmarkData: Data?,
        customPath: String?
    ) -> (accessScopeURL: URL?, stateDBURL: URL) {
        let fallbackStateDBURL = resolvedStateDBURL(customPath: customPath)

        if let bookmarkData {
            print("[CursorProvider] Resolving security-scoped bookmark...")
            do {
                let resolvedURL = try resolveSecurityScopedURL(from: bookmarkData)
                print("[CursorProvider] Resolved bookmark to: \(resolvedURL.path)")
                if isDirectory(resolvedURL) {
                    return (resolvedURL, cursorStateDBURL(for: resolvedURL))
                }
                return (resolvedURL, cursorStateDBURL(for: resolvedURL))
            } catch {
                print("[CursorProvider] Failed to resolve bookmark: \(error), falling back to configured path")
            }
        }

        if let customPath, !customPath.isEmpty {
            print("[CursorProvider] Using configured file path: \(customPath)")
            let url = cursorStateDBURL(for: URL(fileURLWithPath: customPath))
            return (nil, url)
        }

        print("[CursorProvider] No bookmark data, using direct path")
        return (nil, fallbackStateDBURL)
    }

    private func openCursorSnapshotDatabase(at url: URL) -> OpaquePointer? {
        for candidate in cursorDatabaseCandidates(for: url) {
            guard FileManager.default.isReadableFile(atPath: candidate.path) else { continue }

            var db: OpaquePointer?
            let uri = candidate.absoluteString + "?mode=ro&immutable=1"
            if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
               let db {
                return db
            }

            if let db {
        sqlite3_close(db)
    }

}

        return nil
    }

    private func cursorDatabaseCandidates(for url: URL) -> [URL] {
        let stateDBURL = cursorStateDBURL(for: url)

        if stateDBURL.lastPathComponent == "state.vscdb.backup" {
            return [
                stateDBURL,
                stateDBURL.deletingLastPathComponent().appendingPathComponent("state.vscdb")
            ]
        }

        guard stateDBURL.lastPathComponent == "state.vscdb" else {
            return [stateDBURL]
        }

        return [
            stateDBURL,
            stateDBURL.deletingLastPathComponent().appendingPathComponent("state.vscdb.backup")
        ]
    }

    private func resolvedStateDBURL(customPath: String?) -> URL {
        if let customPath, !customPath.isEmpty {
            return cursorStateDBURL(for: URL(fileURLWithPath: customPath))
        }

        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        let realHome = URL(fileURLWithPath: realHomePath)

        return realHome.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    }

    private func cursorStateDBURL(for url: URL) -> URL {
        if url.lastPathComponent == "state.vscdb" || url.lastPathComponent == "state.vscdb.backup" {
            return url
        }

        if isDirectory(url) || url.hasDirectoryPath || url.pathExtension.isEmpty {
            return url.appendingPathComponent("state.vscdb")
        }

        return url
    }

    private func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
        var isStale = false
        let resolvedURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        )
        print("[CursorProvider] Bookmark is stale: \(isStale)")
        return resolvedURL
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
    #else
    private func loadLocalStateSnapshot(credentials: ProviderCredential?) async throws -> CursorLocalStateSnapshot? {
        _ = credentials
        return nil
    }

    private func shouldTreatCredentialTokenAsLocalMetadataOnly(
        _ token: String,
        credentials: ProviderCredential?
    ) -> Bool {
        _ = token
        // iOS builds don't read local Cursor state, so the token is treated as web auth.
        return credentials?.extraFields?["cursorAuthMode"] == "localState"
    }
    #endif

    private func parseUsageResponse(data: Data, localState: CursorLocalStateSnapshot?) throws -> QuotaSnapshot {
        let now = Date()

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Invalid JSON response")
        }

        print("[CursorProvider] Response JSON: \(json)")

        var windows: [QuotaWindow] = []
        let monthStart = parseResetDate(from: json["startOfMonth"] as? String) ?? {
            if let dateString = json["start_of_month"] as? String {
                return parseResetDate(from: dateString)
            }
            return nil
        }()

        let planName = cursorPlanName(
            from: json["plan"] as? String ?? json["tier"] as? String ?? json["plan_type"] as? String,
            localMembershipType: localState?.membershipType
        )
        let supplemental = cursorSupplementalContent(localState: localState, now: now)
        let stats = supplemental.stats
        let signals = supplemental.signals

        if let modelBlock = firstUsageBlock(in: json) {
            let fastUsed = number(in: modelBlock, keys: ["numRequests", "requestsUsed", "fastRequestsUsed", "premiumRequestsUsed"])
            let fastTotal = number(in: modelBlock, keys: ["numRequestsTotal", "requestLimit", "fastRequestsLimit", "premiumRequestsLimit"])

            if fastUsed > 0 || fastTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Fast Requests",
                        windowKind: .monthly,
                        used: fastUsed,
                        total: fastTotal > 0 ? fastTotal : nil,
                        resetDate: monthStart,
                        unit: "requests",
                        subtitle: "Premium model requests"
                    )
                )
            }

            let tokenUsed = number(in: modelBlock, keys: ["numTokens", "tokensUsed"])
            let tokenTotal = number(in: modelBlock, keys: ["maxTokenUsage", "tokenLimit"])
            if tokenUsed > 0 || tokenTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Token Usage",
                        windowKind: .monthly,
                        used: tokenUsed,
                        total: tokenTotal > 0 ? tokenTotal : nil,
                        resetDate: monthStart,
                        unit: "tokens",
                        subtitle: "Model token usage"
                    )
                )
            }
        }

        if windows.isEmpty {
            // Backward-compatible fallback for older payload shapes.
            let fastUsed = number(in: json, keys: ["fastRequestsUsed", "premiumRequestsUsed"])
            let fastTotal = number(in: json, keys: ["fastRequestsLimit", "premiumRequestsLimit"])
            let fastReset = parseResetDate(from: json["resetDate"] as? String)

            if fastUsed > 0 || fastTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Fast Requests",
                        windowKind: .monthly,
                        used: fastUsed,
                        total: fastTotal > 0 ? fastTotal : nil,
                        resetDate: fastReset,
                        unit: "requests",
                        subtitle: "Premium model requests"
                    )
                )
            }

            let slowUsed = number(in: json, keys: ["slowRequestsUsed", "requestsUsed"])
            if slowUsed > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Slow Requests",
                        windowKind: .monthly,
                        used: slowUsed,
                        total: nil,
                        resetDate: nil,
                        unit: "requests",
                        subtitle: "Unlimited with Pro plan"
                    )
                )
            }
        }

        // Zero-usage placeholder. The API returned success but the user
        // hasn't burned any requests this month (numRequests=0,
        // numTokens=0, and limits often null too on Pro). Without this,
        // the card renders empty under the header — visually
        // indistinguishable from a broken integration. Emit a single
        // labelled window so the user can see "Cursor is connected,
        // just unused yet". We only show this on a recognised plan so
        // we don't paper over genuine misconfigurations.
        if windows.isEmpty, !planName.isEmpty {
            windows.append(
                QuotaWindow(
                    label: "Fast Requests",
                    windowKind: .monthly,
                    used: 0,
                    total: nil,
                    resetDate: monthStart,
                    unit: "requests",
                    subtitle: "No usage yet this month"
                )
            )
        }

        let events = cursorActivityEvents(from: localState)

        return QuotaSnapshot(
            providerID: .cursor,
            displayName: "Cursor",
            planName: planName,
            windows: windows,
            stats: stats,
            signals: signals,
            events: events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func cursorLocalMetadataSnapshot(
        localState: CursorLocalStateSnapshot?,
        now: Date,
        authNote: String
    ) -> QuotaSnapshot {
        let supplemental = cursorSupplementalContent(
            localState: localState,
            now: now,
            authNote: authNote
        )

        return QuotaSnapshot(
            providerID: .cursor,
            displayName: "Cursor",
            planName: cursorPlanName(from: nil, localMembershipType: localState?.membershipType),
            windows: [],
            stats: supplemental.stats,
            signals: supplemental.signals,
            events: cursorActivityEvents(from: localState),
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func cursorActivityEvents(from localState: CursorLocalStateSnapshot?) -> [UsageEvent] {
        guard let dailyStats = localState?.dailyStats else { return [] }
        return dailyStats
            .sorted { $0.date > $1.date }
            .map { stat in
                UsageEvent(
                    timestamp: stat.date,
                    // Cursor dailyStats is request-count based. Treat as activity, not tokens, so
                    // the heatmap "today" token total doesn't get wildly inflated.
                    tokens: nil,
                    model: "Cursor",
                    type: .bucket
                )
            }
    }

    private func cursorSupplementalContent(
        localState: CursorLocalStateSnapshot?,
        now: Date,
        authNote: String? = nil
    ) -> (stats: [QuotaStat], signals: [QuotaSignal]) {
        var stats: [QuotaStat] = []
        var signals: [QuotaSignal] = []

        if let authNote {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Live usage needs a web session",
                    message: authNote,
                    severity: .warning,
                    detectedAt: now
                )
            )
        }

        guard let localState else {
            return (stats, signals)
        }

        if let sessionExpiry = localState.sessionExpiry {
            let daysLeft = max(0, sessionExpiry.timeIntervalSince(now) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Session Days Left",
                    value: daysLeft,
                    unit: "days",
                    subtitle: "Based on the locally cached Cursor session token"
                )
            )
        }

        if localState.aiTrackingDayCount30d > 0 {
            stats.append(
                QuotaStat(
                    label: "Tracked AI Days",
                    value: Double(localState.aiTrackingDayCount30d),
                    unit: "days",
                    subtitle: "Local AI coding history rows from the last 30 days"
                )
            )
        }

        if localState.composerSuggestedLines30d > 0 || localState.composerAcceptedLines30d > 0 {
            stats.append(
                QuotaStat(
                    label: "30D Composer Suggested",
                    value: Double(localState.composerSuggestedLines30d),
                    unit: "lines",
                    subtitle: "Cursor composer lines suggested locally"
                )
            )
            stats.append(
                QuotaStat(
                    label: "30D Composer Accepted",
                    value: Double(localState.composerAcceptedLines30d),
                    unit: "lines",
                    subtitle: "Cursor composer lines accepted locally"
                )
            )
        }

        if localState.tabSuggestedLines30d > 0 || localState.tabAcceptedLines30d > 0 {
            stats.append(
                QuotaStat(
                    label: "30D Tab Suggested",
                    value: Double(localState.tabSuggestedLines30d),
                    unit: "lines",
                    subtitle: "Cursor tab lines suggested locally"
                )
            )
            stats.append(
                QuotaStat(
                    label: "30D Tab Accepted",
                    value: Double(localState.tabAcceptedLines30d),
                    unit: "lines",
                    subtitle: "Cursor tab lines accepted locally"
                )
            )
        }

        if let aiPercentage = localState.recentCommit?.aiPercentage {
            stats.append(
                QuotaStat(
                    label: "Recent Commit AI %",
                    value: aiPercentage,
                    unit: "%",
                    subtitle: "AI share reported on the most recent tracked commit"
                )
            )
        }

        if let cachedEmail = localState.cachedEmail, !cachedEmail.isEmpty {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Local Cursor account detected",
                    // Not the address: this signal is cached in the App Group
                    // and uploaded in the CloudKit payload, so the email would
                    // leave the machine. The membership tier the same local
                    // state reports has its own signal below and is the part
                    // worth showing.
                    message: "Using locally cached Cursor account metadata.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        if authNote == nil,
           let membershipType = localState.membershipType,
           !membershipType.isEmpty {
            let membershipPlanName = cursorPlanName(
                from: membershipType,
                localMembershipType: nil
            )
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Membership cached as \(membershipPlanName)",
                    message: "Cursor's local state reports the cached membership tier as `\(membershipType)`.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        return (stats, signals)
    }

    private func parseResetDate(from string: String?) -> Date? {
        guard let string = string else { return nil }
        return ISO8601Timestamp.date(from: string)
    }

    private func firstUsageBlock(in json: [String: Any]) -> [String: Any]? {
        let prioritizedKeys = [
            "gpt-4",
            "gpt-4o",
            "claude-3.5-sonnet",
            "sonnet",
            "fast",
            "usage"
        ]

        for key in prioritizedKeys {
            if let block = json[key] as? [String: Any] {
                return block
            }
        }

        return json.values.compactMap { $0 as? [String: Any] }.first
    }

    private func number(in json: [String: Any], keys: [String]) -> Double {
        for key in keys {
            if let value = json[key] as? Double { return value }
            if let value = json[key] as? Int { return Double(value) }
            if let value = json[key] as? NSNumber { return value.doubleValue }
            if let value = json[key] as? String, let number = Double(value) { return number }
        }
        return 0
    }

    private func cursorPlanName(from rawValue: String?, localMembershipType: String?) -> String {
        let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = localMembershipType?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let rawValue = (normalized?.isEmpty == false ? normalized : fallback),
              !rawValue.isEmpty else {
            return "Plan"
        }

        switch rawValue.lowercased() {
        case "pro":
            return "Pro"
        case "pro_plus", "pro plus", "pro-plus", "pro+":
            return "Pro +"
        case "free":
            return "Free"
        case "business":
            return "Business"
        default:
            return rawValue.capitalized
        }
    }
}

// MARK: - ChatGPT Local Provider Client

/// Reads local ChatGPT macOS app cache activity and turns it into
/// usage-style snapshots without depending on private consumer APIs.
public struct ChatGPTLocalProviderClient: ProviderClient {
    public let providerID: ProviderID = .chatgpt

    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let rootURL = resolvedChatGPTRootURL(credentials: credentials)
        let bookmarkData = chatGPTBookmarkData(from: credentials)
        let reader = ChatGPTDesktopLocalStateReader(fileManager: fileManager)

        print("[ChatGPTLocalProvider] Reading local ChatGPT cache from: \(rootURL.path)")
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var accessURL = rootURL
                var didStartAccessing = false

                if let bookmarkData,
                   let bookmarkedURL = Self.resolvedSecurityScopedURL(from: bookmarkData) {
                    accessURL = bookmarkedURL
                    didStartAccessing = accessURL.startAccessingSecurityScopedResource()
                    print("[ChatGPTLocalProvider] Using security-scoped bookmark: \(accessURL.path)")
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
    }

    private func resolvedChatGPTRootURL(credentials: ProviderCredential?) -> URL {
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

        return URL(fileURLWithPath: realHomePath)
            .appendingPathComponent("Library/Application Support/com.openai.chat")
    }

    private func chatGPTBookmarkData(from credentials: ProviderCredential?) -> Data? {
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
}

private struct ChatGPTDesktopLocalStateReader: @unchecked Sendable {
    private let fileManager: FileManager

    init(fileManager: FileManager) {
        self.fileManager = fileManager
    }

    func loadSnapshot(rootURL: URL) throws -> QuotaSnapshot {
        guard fileManager.fileExists(atPath: rootURL.path) else {
            throw ProviderFetchError.notConfigured
        }

        let metadata = loadMetadata(rootURL: rootURL)
        let totalChats = metadata.cachedConversationCount + metadata.projectConversationCount
        guard totalChats > 0 || metadata.draftCount > 0 || metadata.projectCount > 0 else {
            throw ProviderFetchError.notConfigured
        }

        let now = Date()
        let windows = [
            QuotaWindow(
                label: "24H Active Chats",
                windowKind: .daily,
                used: Double(metadata.activeConversationCount24h),
                total: nil,
                resetDate: nil,
                unit: "chats",
                subtitle: "Local conversation caches updated in the last 24 hours"
            ),
            QuotaWindow(
                label: "7D Active Chats",
                windowKind: .weekly,
                used: Double(metadata.activeConversationCount7d),
                total: nil,
                resetDate: nil,
                unit: "chats",
                subtitle: "Chats updated in the last 7 days"
            ),
            QuotaWindow(
                label: "30D Active Chats",
                windowKind: .monthly,
                used: Double(metadata.activeConversationCount30d),
                total: nil,
                resetDate: nil,
                unit: "chats",
                subtitle: "Chats updated in the last 30 days"
            )
        ]

        var stats = [
            QuotaStat(
                label: "Cached Chats",
                value: Double(totalChats),
                unit: "chats",
                subtitle: "Local ChatGPT conversation cache files"
            ),
            QuotaStat(
                label: "Drafts",
                value: Double(metadata.draftCount),
                unit: "drafts",
                subtitle: "Local unsent or in-progress drafts"
            ),
            QuotaStat(
                label: "Projects",
                value: Double(metadata.projectCount),
                unit: "projects",
                subtitle: "Project folders cached by the ChatGPT desktop app"
            )
        ]

        if metadata.projectConversationCount > 0 {
            stats.append(
                QuotaStat(
                    label: "Project Chats",
                    value: Double(metadata.projectConversationCount),
                    unit: "chats",
                    subtitle: "Cached chats inside ChatGPT Projects"
                )
            )
        }

        if let messageSendCount = metadata.messageSendCount {
            stats.append(
                QuotaStat(
                    label: "Local Sends",
                    value: Double(messageSendCount),
                    unit: "msg",
                    subtitle: "Desktop app local send counter"
                )
            )
        }

        if let voiceSessionCount = metadata.voiceSessionCount {
            stats.append(
                QuotaStat(
                    label: "Voice Sessions",
                    value: Double(voiceSessionCount),
                    unit: "sessions",
                    subtitle: "Voice sessions recorded in local ChatGPT prefs"
                )
            )
        }

        if let latestConversationDate = metadata.latestConversationDate {
            let ageDays = max(0, now.timeIntervalSince(latestConversationDate) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Last Activity Age",
                    value: ageDays,
                    unit: "days",
                    subtitle: "Since the newest cached chat activity on this Mac"
                )
            )
        }

        var signals: [QuotaSignal] = []
        if let lastSelectedModel = metadata.lastSelectedModel, !lastSelectedModel.isEmpty {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Last selected model cached locally",
                    message: "The local ChatGPT app preferences show `\(lastSelectedModel)` as the most recent model used on this Mac.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        return QuotaSnapshot(
            providerID: .chatgpt,
            displayName: "ChatGPT",
            planName: metadata.planName,
            windows: windows,
            stats: stats,
            signals: signals,
            events: metadata.events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func loadMetadata(rootURL: URL) -> ChatGPTLocalMetadata {
        var metadata = ChatGPTLocalMetadata()
        metadata.accountID = discoverAccountID(in: rootURL)

        var allConversationInfos: [ChatGPTConversationInfo] = []

        if let conversationsRoot = firstMatchingDirectory(in: rootURL, prefix: "conversations-v3-") {
            let infos = conversationInfos(in: conversationsRoot)
            metadata.cachedConversationCount = infos.count
            allConversationInfos.append(contentsOf: infos)
        }

        let projectDirectories = projectDirectories(in: rootURL)
        metadata.projectCount = projectDirectories.count

        for projectDirectory in projectDirectories {
            guard let conversationsRoot = firstMatchingDirectory(in: projectDirectory, prefix: "conversations-v3-") else {
                continue
            }

            let infos = conversationInfos(in: conversationsRoot)
            metadata.projectConversationCount += infos.count
            allConversationInfos.append(contentsOf: infos)
        }

        if let draftsRoot = firstMatchingDirectory(in: rootURL, prefix: "drafts-v2-") {
            metadata.draftCount = dataFileCount(in: draftsRoot)
        }

        if let latestConversationDate = allConversationInfos.map(\.modificationDate).max() {
            metadata.latestConversationDate = latestConversationDate
        }

        let now = Date()
        let dayStart = now.addingTimeInterval(-24 * 60 * 60)
        let weekStart = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let monthStart = now.addingTimeInterval(-30 * 24 * 60 * 60)

        metadata.activeConversationCount24h = allConversationInfos.filter { $0.modificationDate >= dayStart }.count
        metadata.activeConversationCount7d = allConversationInfos.filter { $0.modificationDate >= weekStart }.count
        metadata.activeConversationCount30d = allConversationInfos.filter { $0.modificationDate >= monthStart }.count

        metadata.events = allConversationInfos.filter { $0.modificationDate >= monthStart }.map {
            UsageEvent(timestamp: $0.modificationDate, type: .activity)
        }

        loadPreferenceMetadata(rootURL: rootURL, into: &metadata)
        return metadata
    }

    private func discoverAccountID(in rootURL: URL) -> String? {
        let prefixes = [
            "conversations-v3-",
            "drafts-v2-",
            "models-",
            "gizmos-",
            "system-hints-"
        ]

        guard let contents = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for url in contents {
            let name = url.lastPathComponent
            for prefix in prefixes where name.hasPrefix(prefix) {
                let suffix = String(name.dropFirst(prefix.count))
                if !suffix.isEmpty {
                    return suffix
                }
            }
        }

        return nil
    }

    private func firstMatchingDirectory(in rootURL: URL, prefix: String) -> URL? {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        return contents.first { url in
            guard let isDirectory = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else {
                return false
            }
            return isDirectory == true && url.lastPathComponent.hasPrefix(prefix)
        }
    }

    private func projectDirectories(in rootURL: URL) -> [URL] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents.filter { url in
            guard let isDirectory = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else {
                return false
            }
            return isDirectory == true && url.lastPathComponent.hasPrefix("project-")
        }
    }

    private func conversationInfos(in rootURL: URL) -> [ChatGPTConversationInfo] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents.compactMap { url in
            guard url.pathExtension.lowercased() == "data" else { return nil }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true else {
                return nil
            }

            return ChatGPTConversationInfo(
                url: url,
                modificationDate: values.contentModificationDate ?? .distantPast
            )
        }
    }

    private func dataFileCount(in rootURL: URL) -> Int {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        return contents.filter { url in
            guard url.pathExtension.lowercased() == "data" else { return false }
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.count
    }

    private func loadPreferenceMetadata(rootURL: URL, into metadata: inout ChatGPTLocalMetadata) {
        let libraryURL = rootURL.deletingLastPathComponent().deletingLastPathComponent()
        let prefsURL = libraryURL.appendingPathComponent("Preferences/com.openai.chat.plist")
        let statsigURL = libraryURL.appendingPathComponent("Preferences/com.openai.chat.StatsigService.plist")

        if let statsig = propertyListDictionary(at: statsigURL) {
            if let accountID = nonEmptyString(statsig["accountID"]) {
                metadata.accountID = metadata.accountID ?? accountID
            }

            if let planType = nonEmptyString(statsig["planType"]) {
                metadata.planName = chatGPTPlanName(from: planType)
            }
        }

        guard let prefs = propertyListDictionary(at: prefsURL) else {
            return
        }

        if metadata.accountID == nil {
            metadata.accountID = accountIdentifier(fromPreferences: prefs)
        }

        if let accountID = metadata.accountID {
            metadata.messageSendCount = integerValue(prefs["messageSendCount_\(accountID)"])
            metadata.voiceSessionCount = integerValue(prefs["voiceTrainingPromptVoiceSessionCount_\(accountID)"])

            if let settingsResponse = nonEmptyString(prefs["lastAccountSettingsResponse_\(accountID)"]),
               let json = jsonDictionary(from: settingsResponse),
               let settings = json["settings"] as? [String: Any],
               let lastUsedModelConfig = settings["lastUsedModelConfig"] as? [String: Any],
               let slugs = lastUsedModelConfig["slugs"] as? [String: Any] {
                metadata.lastSelectedModel = nonEmptyString(slugs["macosApp"])
                    ?? nonEmptyString(slugs["default"])
                    ?? metadata.lastSelectedModel
            }
        }

        if let lastSelectedConversation = nonEmptyString(prefs["lastSelectedConversation"]),
           let json = jsonDictionary(from: lastSelectedConversation) {
            metadata.lastSelectedModel = nonEmptyString(json["modelSlug"]) ?? metadata.lastSelectedModel
        }
    }

    private func propertyListDictionary(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = value as? [String: Any] else {
            return nil
        }

        return dict
    }

    private func jsonDictionary(from string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              let dict = value as? [String: Any] else {
            return nil
        }

        return dict
    }

    private func accountIdentifier(fromPreferences preferences: [String: Any]) -> String? {
        for key in preferences.keys where key.hasPrefix("messageSendCount_") {
            return String(key.dropFirst("messageSendCount_".count))
        }
        return nil
    }

    private func integerValue(_ value: Any?) -> Int? {
        if let intValue = value as? Int { return intValue }
        if let number = value as? NSNumber { return number.intValue }
        if let doubleValue = value as? Double { return Int(doubleValue) }
        return nil
    }

    private func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func chatGPTPlanName(from rawValue: String) -> String {
        switch rawValue.lowercased() {
        case "plus":
            return "ChatGPT Plus"
        case "pro":
            return "ChatGPT Pro"
        case "go":
            return "ChatGPT Go"
        case "free":
            return "ChatGPT Free"
        default:
            return "ChatGPT \(rawValue.capitalized)"
        }
    }
}

private struct ChatGPTConversationInfo {
    let url: URL
    let modificationDate: Date
}

private struct ChatGPTLocalMetadata {
    var accountID: String?
    var cachedConversationCount: Int = 0
    var projectConversationCount: Int = 0
    var draftCount: Int = 0
    var projectCount: Int = 0
    var activeConversationCount24h: Int = 0
    var activeConversationCount7d: Int = 0
    var activeConversationCount30d: Int = 0
    var latestConversationDate: Date?
    var planName: String?
    var messageSendCount: Int?
    var voiceSessionCount: Int?
    var lastSelectedModel: String?
    var events: [UsageEvent] = []
}

// MARK: - Claude OAuth Response

struct ClaudeOAuthWindow: Decodable {
    let utilization: Double?
    let resetAt: Date?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetAt = "resets_at"
    }
}

enum ClaudeOAuthModelWindowMapper {
    static func quotaWindow(
        label: String,
        subtitle: String,
        from window: ClaudeOAuthWindow?
    ) -> QuotaWindow? {
        guard let window, let utilization = window.utilization else {
            return nil
        }

        return QuotaWindow(
            label: label,
            windowKind: .weekly,
            used: utilization,
            total: 100,
            resetDate: window.resetAt,
            unit: "%",
            subtitle: subtitle
        )
    }

    static func fableQuotaWindow(from window: ClaudeOAuthWindow?) -> QuotaWindow? {
        quotaWindow(
            label: "🪐 Fable",
            subtitle: fableSubtitle(for: window?.utilization),
            from: window
        )
    }

    private static func fableSubtitle(for utilization: Double?) -> String {
        guard let utilization, utilization <= 0 else {
            return "Fable 7-day rolling window"
        }
        return "You haven't used Fable yet"
    }
}

struct ClaudeOAuthLimit: Decodable {
    let group: String?
    let kind: String?
    let percent: Double?
    let resetAt: Date?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case group
        case kind
        case percent
        case resetAt = "resets_at"
        case scope
    }

    init(group: String?, kind: String?, percent: Double?, resetAt: Date?, scope: String?) {
        self.group = group
        self.kind = kind
        self.percent = percent
        self.resetAt = resetAt
        self.scope = scope
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        group = try container.decodeIfPresent(String.self, forKey: .group)
        kind = try container.decodeIfPresent(String.self, forKey: .kind)
        percent = try container.decodeIfPresent(Double.self, forKey: .percent)
        resetAt = try container.decodeIfPresent(Date.self, forKey: .resetAt)
        scope = try? container.decodeIfPresent(String.self, forKey: .scope)
    }

    var isFableWeeklyLimit: Bool {
        let normalizedGroup = group?.lowercased()
        let normalizedKind = kind?.lowercased()
        let normalizedScope = scope?.lowercased()

        return normalizedGroup == "weekly"
            && (
                normalizedKind == "weekly_scoped"
                    || normalizedKind?.contains("fable") == true
                    || normalizedScope?.contains("fable") == true
            )
    }

    var oauthWindow: ClaudeOAuthWindow? {
        guard let percent else { return nil }
        return ClaudeOAuthWindow(utilization: percent, resetAt: resetAt)
    }
}

struct ClaudeOAuthExtraUsage: Decodable {
    let isEnabled: Bool
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?
    let currency: String?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case monthlyLimit = "monthly_limit"
        case usedCredits = "used_credits"
        case utilization
        case currency
    }
}

struct ClaudePrepaidCreditsResponse: Decodable {
    let amount: Double
    let currency: String
}

nonisolated enum ClaudeUsageCreditMapper {
    /// Claude Code's OAuth schema reports money in currency minor units.
    private static func currencyAmount(_ minorUnits: Double, currency: String) -> (Double, String)? {
        let code = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard minorUnits.isFinite, minorUnits >= 0,
              Locale.commonISOCurrencyCodes.contains(code) else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        return (minorUnits / pow(10, Double(formatter.maximumFractionDigits)), code)
    }

    static func prepaidBalance(from response: ClaudePrepaidCreditsResponse) -> QuotaBalance? {
        guard let (amount, currency) = currencyAmount(response.amount, currency: response.currency) else { return nil }
        return QuotaBalance(label: "Usage Credits", amount: amount, unit: currency,
                            subtitle: "Remaining purchased credits reported by Claude")
    }

    static func extraUsageBalances(from extra: ClaudeOAuthExtraUsage?) -> [QuotaBalance] {
        guard let extra, extra.isEnabled, let used = extra.usedCredits,
              let (usedAmount, currency) = currencyAmount(used, currency: extra.currency ?? "USD") else { return [] }
        if let limit = extra.monthlyLimit,
           let (limitAmount, _) = currencyAmount(limit, currency: currency) {
            return [QuotaBalance(label: "Extra usage limit remaining", amount: max(0, limitAmount - usedAmount),
                                 unit: currency,
                                 subtitle: "\(usedAmount.compactString) of \(limitAmount.compactString) \(currency) used this month; purchased balance is separate")]
        }
        return [QuotaBalance(label: "Extra usage used", amount: usedAmount, unit: currency,
                             subtitle: "Additional usage this month; purchased balance is separate")]
    }
}

/// Mirrors Claude Code's read-only prepaid balance request, using the same OAuth account.
/// Failure is supplemental: it must never erase successfully fetched quota windows.
struct ClaudePrepaidCreditsClient {
    let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    static func request(token: String, organizationID: String?) -> URLRequest? {
        guard let organizationID, UUID(uuidString: organizationID) != nil,
              let url = URL(string: "https://api.anthropic.com/api/oauth/organizations/\(organizationID)/prepaid/credits") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(organizationID, forHTTPHeaderField: "x-organization-uuid")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func fetchBalance(token: String, organizationID: String?) async -> QuotaBalance? {
        guard let request = Self.request(token: token, organizationID: organizationID) else { return nil }
        do {
            let (data, response) = try await session.data(for: request, delegate: ClaudePrepaidRedirectPolicy())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  data.count <= 1_048_576,
                  let balance = try? JSONDecoder().decode(ClaudePrepaidCreditsResponse.self, from: data) else { return nil }
            return ClaudeUsageCreditMapper.prepaidBalance(from: balance)
        } catch {
            return nil
        }
    }
}

private final class ClaudePrepaidRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - API usage reporting (Console / organisation cost reports)

/// Admin keys that read a Console / organisation bill. They live beside the
/// account's own credential in Keychain (`ProviderCredential.extraFields`),
/// are never injected anywhere, and only ever reach the vendor's documented
/// cost endpoint. Mirrors TaskWraith's API usage key store so both apps
/// describe the same figure the same way.
enum APIUsageCredentialField {
    /// Anthropic Admin API key (`sk-ant-admin01-…`), stored on the Claude card.
    static let anthropicAdminKey = "anthropicAdminAPIKey"
    static let anthropicPrepaidAmountUSD = "anthropicPrepaidAmountUSD"
    static let anthropicPrepaidStartDate = "anthropicPrepaidStartDate"
    /// OpenAI organisation admin key, stored on the Codex card.
    static let openAIAdminKey = "openaiAdminAPIKey"
    /// Optional `proj_…` id that narrows the OpenAI bill to one project.
    static let openAIProjectID = "openaiCostProjectID"

    static func adminKey(for provider: APIUsageReportProvider, in credentials: ProviderCredential?) -> String? {
        let field = provider == .anthropic ? anthropicAdminKey : openAIAdminKey
        let stored = credentials?.extraFields?[field]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Honor an Admin key saved in the older, single-token form too, but
        // never turn the subscription's OAuth token into an API credential.
        let legacy = provider == .anthropic && credentials?.normalizedAccessToken?.hasPrefix("sk-ant-admin") == true
            ? credentials?.normalizedAccessToken : nil
        let value = stored.isEmpty ? (legacy ?? "") : stored
        guard !value.isEmpty, value.utf8.count <= 4096 else { return nil }
        return value
    }

    /// A `proj_…` identifier is not a credential, but it is query input, so
    /// anything outside the documented id alphabet is dropped rather than sent.
    static func openAIProjectID(in credentials: ProviderCredential?) -> String? {
        let value = credentials?.extraFields?[openAIProjectID]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty, value.count <= 128,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return nil
        }
        return value
    }
}

enum ClaudePrepaidTracking {
    static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func startDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), dateString(date) == value else { return nil }
        return date
    }

    static func amount(in credentials: ProviderCredential?) -> Double? {
        guard let text = credentials?.extraFields?[APIUsageCredentialField.anthropicPrepaidAmountUSD],
              let amount = APIUsageCostReportParser.decimal(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              amount >= 0 else { return nil }
        return amount
    }
}

enum APIUsageReportProvider: String, CaseIterable, Hashable {
    case anthropic
    case openai

    var vendorName: String { self == .anthropic ? "Anthropic" : "OpenAI" }
    /// The Usage Credits row suffix: "Claude · Console API", "Codex · OpenAI API".
    var reportLabel: String { self == .anthropic ? "Console API" : "OpenAI API" }
    var keyName: String { self == .anthropic ? "Anthropic Admin API key" : "OpenAI admin API key" }
}

enum APIUsageReportFailure: Error, Equatable {
    case unauthorized(Int)
    case rateLimited
    case http(Int)
    case network
    case parse

    func message(for provider: APIUsageReportProvider) -> String {
        switch self {
        case .unauthorized(let status):
            return "\(provider.vendorName) rejected the key (HTTP \(status)). API usage needs an organisation admin key or equivalent Admin API credential; a workspace key cannot read costs."
        case .rateLimited:
            return "\(provider.vendorName) rate-limited the usage report. Limit Counter will retry later."
        case .http(let status):
            return "\(provider.vendorName) usage report returned HTTP \(status)."
        case .network:
            return "\(provider.vendorName) usage report could not be reached."
        case .parse:
            return "\(provider.vendorName) usage report could not be read; the figure is withheld rather than guessed."
        }
    }
}

struct APIUsageReading: Equatable {
    let total: Double
    let currency: String
    let bucketCount: Int
    let lineItemCount: Int
}

/// The UTC calendar month containing `now`: [first of the month, now) plus
/// the next month boundary. `end` is truncated to the minute so repeated
/// reads inside a minute ask the same question.
struct APIUsagePeriod: Equatable {
    let start: Date
    let end: Date
    let nextReset: Date

    static func utcMonthToDate(now: Date) -> APIUsagePeriod {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        let nextReset = calendar.date(byAdding: .month, value: 1, to: start) ?? start
        let truncated = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
        return APIUsagePeriod(start: start, end: max(truncated, start.addingTimeInterval(60)), nextReset: nextReset)
    }
}

/// Pure page parsers for the two cost reports. Both fail closed: an amount
/// that cannot be read makes the whole page `nil`, never a zero, because a
/// fabricated $0.00 is the most dangerous wrong answer a spend readout can give.
enum APIUsageCostReportParser {
    /// `GET /v1/organizations/cost_report`: amounts are USD cents as decimal
    /// strings ("1234.5"), daily buckets, `has_more` / `next_page`.
    struct AnthropicPage: Equatable {
        let cents: Double
        let bucketCount: Int
        let lineItemCount: Int
        let nextPage: String?
    }

    /// `GET /v1/organization/costs`: each result carries
    /// `amount: { value, currency }` in whole currency units (dollars).
    struct OpenAIPage: Equatable {
        let total: Double
        let currency: String?
        let bucketCount: Int
        let lineItemCount: Int
        let nextPage: String?
    }

    /// Decimal string or JSON number; nil for anything else (including booleans).
    static func decimal(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            return double.isFinite ? double : nil
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            guard trimmed.range(of: #"^-?\d+(?:\.\d+)?$"#, options: .regularExpression) != nil,
                  let double = Double(trimmed), double.isFinite else { return nil }
            return double
        }
        return nil
    }

    private static func nextPage(in object: [String: Any]) -> String? {
        guard (object["has_more"] as? Bool) == true,
              let page = object["next_page"] as? String, !page.isEmpty else { return nil }
        return page
    }

    static func anthropicPage(_ data: Data) -> AnthropicPage? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let buckets = object["data"] as? [Any] else { return nil }
        var cents = 0.0
        var lineItems = 0
        for bucket in buckets {
            guard let bucket = bucket as? [String: Any] else { return nil }
            guard let rawResults = bucket["results"], !(rawResults is NSNull) else { continue }
            guard let results = rawResults as? [Any] else { return nil }
            for result in results {
                guard let result = result as? [String: Any], let amount = decimal(result["amount"]) else { return nil }
                if let currency = result["currency"] as? String, currency.uppercased() != "USD" { return nil }
                cents += amount
                lineItems += 1
            }
        }
        return AnthropicPage(cents: cents, bucketCount: buckets.count, lineItemCount: lineItems, nextPage: nextPage(in: object))
    }

    static func openAIPage(_ data: Data) -> OpenAIPage? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let buckets = object["data"] as? [Any] else { return nil }
        var total = 0.0
        var currency: String?
        var lineItems = 0
        for bucket in buckets {
            guard let bucket = bucket as? [String: Any] else { return nil }
            guard let rawResults = bucket["results"], !(rawResults is NSNull) else { continue }
            guard let results = rawResults as? [Any] else { return nil }
            for result in results {
                guard let result = result as? [String: Any],
                      let amount = result["amount"] as? [String: Any],
                      let value = decimal(amount["value"]) else { return nil }
                if let unit = (amount["currency"] as? String)?.trimmingCharacters(in: .whitespaces), !unit.isEmpty {
                    let normalized = unit.uppercased()
                    if let currency, currency != normalized { return nil }
                    currency = normalized
                }
                total += value
                lineItems += 1
            }
        }
        return OpenAIPage(total: total, currency: currency, bucketCount: buckets.count,
                          lineItemCount: lineItems, nextPage: nextPage(in: object))
    }
}

/// Read-only fetches of the two documented cost endpoints. No cookies, no
/// redirects, bounded pages and bodies; the key goes only to its own host.
struct APIUsageReportClient {
    static let anthropicCostReportURL = URL(string: "https://api.anthropic.com/v1/organizations/cost_report")!
    static let openAICostsURL = URL(string: "https://api.openai.com/v1/organization/costs")!
    static let anthropicVersion = "2023-06-01"
    static let userAgent = "LimitCounter (https://github.com/boggspa/LimitCounter)"
    static let maxPages = 8
    static let maxResponseBytes = 4 * 1024 * 1024
    static let requestTimeout: TimeInterval = 10

    private static let rfc3339: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    static func anthropicRequest(adminKey: String, period: APIUsagePeriod, page: String? = nil) -> URLRequest {
        var components = URLComponents(url: anthropicCostReportURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "starting_at", value: rfc3339.string(from: period.start)),
            URLQueryItem(name: "ending_at", value: rfc3339.string(from: period.end)),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        if let page { items.append(URLQueryItem(name: "page", value: page)) }
        components.queryItems = items
        var request = baseRequest(url: components.url ?? anthropicCostReportURL)
        request.setValue(adminKey, forHTTPHeaderField: "x-api-key")
        request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        return request
    }

    static func openAIRequest(adminKey: String, projectID: String?, period: APIUsagePeriod, page: String? = nil) -> URLRequest {
        var components = URLComponents(url: openAICostsURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "start_time", value: String(Int(period.start.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(period.end.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        if let projectID { items.append(URLQueryItem(name: "project_ids", value: projectID)) }
        if let page { items.append(URLQueryItem(name: "page", value: page)) }
        components.queryItems = items
        var request = baseRequest(url: components.url ?? openAICostsURL)
        request.setValue("Bearer \(adminKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func baseRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    func fetch(
        provider: APIUsageReportProvider,
        adminKey: String,
        projectID: String?,
        period: APIUsagePeriod
    ) async -> Result<APIUsageReading, APIUsageReportFailure> {
        var total = 0.0
        var currency: String?
        var buckets = 0
        var lineItems = 0
        var page: String?
        for _ in 0..<Self.maxPages {
            let request = provider == .anthropic
                ? Self.anthropicRequest(adminKey: adminKey, period: period, page: page)
                : Self.openAIRequest(adminKey: adminKey, projectID: projectID, period: period, page: page)
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: ClaudePrepaidRedirectPolicy())
            } catch {
                return .failure(.network)
            }
            guard let http = response as? HTTPURLResponse else { return .failure(.network) }
            switch http.statusCode {
            case 200..<300: break
            case 401, 403: return .failure(.unauthorized(http.statusCode))
            case 429: return .failure(.rateLimited)
            default: return .failure(.http(http.statusCode))
            }
            guard data.count <= Self.maxResponseBytes else { return .failure(.parse) }
            switch provider {
            case .anthropic:
                guard let parsed = APIUsageCostReportParser.anthropicPage(data) else { return .failure(.parse) }
                total += parsed.cents
                currency = "USD"
                buckets += parsed.bucketCount
                lineItems += parsed.lineItemCount
                page = parsed.nextPage
            case .openai:
                guard let parsed = APIUsageCostReportParser.openAIPage(data) else { return .failure(.parse) }
                if let unit = parsed.currency {
                    if let currency, currency != unit { return .failure(.parse) }
                    currency = unit
                }
                total += parsed.total
                buckets += parsed.bucketCount
                lineItems += parsed.lineItemCount
                page = parsed.nextPage
            }
            if page == nil { break }
        }
        let amount = provider == .anthropic ? (total / 100).rounded(toPlaces: 2) : total.rounded(toPlaces: 2)
        return .success(APIUsageReading(total: amount, currency: currency ?? "USD",
                                        bucketCount: buckets, lineItemCount: lineItems))
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}

/// Serves each account's admin-key cost report with a 15-minute fresh window
/// and a 5-minute backoff after a failure, so the dashboard's refresh bursts
/// stay well inside Anthropic's one-poll-a-minute allowance and the ~5-minute
/// lag before cost data lands. A failure after a successful read serves the
/// last report flagged stale; a failure with nothing cached yields a report
/// that carries the reason, so the row can say why instead of showing zero.
/// Keys are hashed into the cache key and never stored here.
final class APIUsageReportLane: @unchecked Sendable {
    static let shared = APIUsageReportLane()
    static let defaultFreshTTL: TimeInterval = 15 * 60
    static let defaultFailureBackoff: TimeInterval = 5 * 60
    private static let entryRetention: TimeInterval = 24 * 60 * 60

    private struct Entry {
        var report: QuotaAPIUsageReport?
        var fetchedAt: Date?
        var lastFailureAt: Date?
        var lastFailure: String?
        var touchedAt: Date
    }

    private let client: APIUsageReportClient
    private let freshTTL: TimeInterval
    private let failureBackoff: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    init(
        client: APIUsageReportClient = APIUsageReportClient(),
        freshTTL: TimeInterval = APIUsageReportLane.defaultFreshTTL,
        failureBackoff: TimeInterval = APIUsageReportLane.defaultFailureBackoff,
        now: @escaping () -> Date = { Date() }
    ) {
        self.client = client
        self.freshTTL = freshTTL
        self.failureBackoff = failureBackoff
        self.now = now
    }

    /// The snapshot with this account's report attached, or unchanged when
    /// the account stores no admin key for `provider`.
    func attaching(
        _ provider: APIUsageReportProvider,
        to snapshot: QuotaSnapshot,
        credentials: ProviderCredential?
    ) async -> QuotaSnapshot {
        guard let report = await report(for: provider, credentials: credentials) else { return snapshot }
        return snapshot.withAPIUsage(report)
    }

    func report(for provider: APIUsageReportProvider, credentials: ProviderCredential?, userInitiated: Bool = false) async -> QuotaAPIUsageReport? {
        guard let adminKey = APIUsageCredentialField.adminKey(for: provider, in: credentials) else { return nil }
        let projectID = provider == .openai ? APIUsageCredentialField.openAIProjectID(in: credentials) : nil
        let at = now()
        let monthlyPeriod = APIUsagePeriod.utcMonthToDate(now: at)
        let prepaidAmount = provider == .anthropic ? ClaudePrepaidTracking.amount(in: credentials) : nil
        let prepaidText = provider == .anthropic
            ? credentials?.extraFields?[APIUsageCredentialField.anthropicPrepaidAmountUSD]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            : ""
        if !prepaidText.isEmpty && prepaidAmount == nil {
            return Self.failureReport(provider: provider, message: "Enter a non-negative prepaid amount in USD.", period: monthlyPeriod, at: at)
        }
        let prepaidStart = credentials?.extraFields?[APIUsageCredentialField.anthropicPrepaidStartDate]
            .flatMap(ClaudePrepaidTracking.startDate)
        let period: APIUsagePeriod
        if prepaidAmount != nil {
            guard let prepaidStart, prepaidStart <= at else {
                return Self.failureReport(provider: provider, message: "Choose a valid prepaid tracking start date (UTC), no later than today.", period: monthlyPeriod, at: at)
            }
            period = APIUsagePeriod(start: prepaidStart, end: monthlyPeriod.end, nextReset: monthlyPeriod.nextReset)
        } else {
            period = monthlyPeriod
        }
        let scope = "\(projectID ?? "")|\(period.start.timeIntervalSince1970)|\(prepaidAmount == nil ? "monthly" : "prepaid")"
        let key = Self.cacheKey(provider: provider, adminKey: adminKey, projectID: scope)

        lock.lock()
        entries = entries.filter { at.timeIntervalSince($0.value.touchedAt) < Self.entryRetention }
        var entry = entries[key] ?? Entry(touchedAt: at)
        entry.touchedAt = at
        entries[key] = entry
        lock.unlock()

        if let report = entry.report, let fetchedAt = entry.fetchedAt,
           at.timeIntervalSince(fetchedAt) < freshTTL,
           !userInitiated || at.timeIntervalSince(fetchedAt) < 60 {
            return report.withPrepaidAmountUSD(prepaidAmount)
        }
        if let lastFailureAt = entry.lastFailureAt, at.timeIntervalSince(lastFailureAt) < failureBackoff {
            return entry.report?.markedStale().withPrepaidAmountUSD(prepaidAmount)
                ?? Self.failureReport(provider: provider, message: entry.lastFailure ?? APIUsageReportFailure.network.message(for: provider),
                                      period: period, at: at)
        }

        let outcome = await client.fetch(provider: provider, adminKey: adminKey, projectID: projectID, period: period)
        let readAt = now()
        lock.lock()
        defer { lock.unlock() }
        var updated = entries[key] ?? entry
        switch outcome {
        case .success(let reading):
            let report = QuotaAPIUsageReport(
                id: updated.report?.id ?? UUID(),
                label: provider.reportLabel,
                amount: reading.total,
                currency: reading.currency,
                detail: prepaidAmount != nil
                    ? "Spend since \(ClaudePrepaidTracking.dateString(period.start)) (UTC) · Anthropic Console, whole organisation"
                    : Self.detail(provider: provider, projectID: projectID),
                periodStart: period.start,
                periodEnd: period.nextReset,
                fetchedAt: readAt,
                prepaidAmountUSD: prepaidAmount
            )
            updated.report = report
            updated.fetchedAt = readAt
            updated.lastFailureAt = nil
            updated.lastFailure = nil
            entries[key] = updated
            return report
        case .failure(let failure):
            let message = failure.message(for: provider)
            updated.lastFailureAt = readAt
            updated.lastFailure = message
            entries[key] = updated
            return updated.report?.markedStale().withPrepaidAmountUSD(prepaidAmount)
                ?? Self.failureReport(provider: provider, message: message, period: period, at: readAt)
        }
    }

    static func detail(provider: APIUsageReportProvider, projectID: String?) -> String {
        switch provider {
        case .anthropic:
            return "Month to date (UTC) · Anthropic Console cost report"
        case .openai:
            let scope = projectID.map { "project \($0)" } ?? "whole organisation"
            return "Month to date (UTC) · OpenAI costs, \(scope)"
        }
    }

    private static func failureReport(
        provider: APIUsageReportProvider,
        message: String,
        period: APIUsagePeriod,
        at: Date
    ) -> QuotaAPIUsageReport {
        QuotaAPIUsageReport(
            label: provider.reportLabel,
            amount: nil,
            currency: "USD",
            detail: detail(provider: provider, projectID: nil),
            periodStart: period.start,
            periodEnd: period.nextReset,
            fetchedAt: at,
            failureMessage: message
        )
    }

    private static func cacheKey(provider: APIUsageReportProvider, adminKey: String, projectID: String?) -> String {
        let digest = SHA256.hash(data: Data("\(adminKey)\u{0}\(projectID ?? "")".utf8))
        return "\(provider.rawValue)|" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

struct ClaudeOAuthUsageResponse: Decodable {
    let fiveHour: ClaudeOAuthWindow?
    let sevenDay: ClaudeOAuthWindow?
    let sevenDayOpus: ClaudeOAuthWindow?
    let sevenDayFable: ClaudeOAuthWindow?
    let sevenDaySonnet: ClaudeOAuthWindow?
    let sevenDayOAuthApps: ClaudeOAuthWindow?
    let limits: [ClaudeOAuthLimit]?
    let extraUsage: ClaudeOAuthExtraUsage?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case sevenDayOpus = "seven_day_opus"
        case sevenDayFable = "seven_day_fable"
        case sevenDaySonnet = "seven_day_sonnet"
        case sevenDayOAuthApps = "seven_day_oauth_apps"
        case limits
        case extraUsage = "extra_usage"
    }

    var fableWeeklyWindow: ClaudeOAuthWindow? {
        sevenDayFable
            ?? limits?.first { $0.isFableWeeklyLimit }?.oauthWindow
            ?? sevenDaySonnet
    }
}

struct ClaudeOAuthProfileResponse: Decodable {
    struct Organization: Decodable {
        let uuid: String?
        let rateLimitTier: String?
        let organizationType: String?

        enum CodingKeys: String, CodingKey {
            case uuid
            case rateLimitTier = "rate_limit_tier"
            case organizationType = "organization_type"
        }
    }

    struct Account: Decodable {
        let uuid: String?
        let emailAddress: String?

        enum CodingKeys: String, CodingKey {
            case uuid
            case emailAddress = "email_address"
        }
    }

    let organization: Organization?
    let account: Account?

    var planInfo: ClaudePlanInfo? {
        ClaudePlanResolver.resolve(
            subscriptionType: nil,
            rateLimitTier: organization?.rateLimitTier,
            organizationType: organization?.organizationType
        )
    }

    /// Who is signed in, hashed. The organisation and account UUIDs are the
    /// stable pair; the email is only a fallback for a response without them.
    /// Nothing identifying is kept: see `ProviderAccountFingerprint`.
    var accountFingerprint: String? {
        let ids = [organization?.uuid, account?.uuid].compactMap { $0 }
        if !ids.isEmpty {
            return ProviderAccountFingerprint.make(providerID: .claude, components: ids)
        }
        if let email = account?.emailAddress {
            return ProviderAccountFingerprint.make(providerID: .claude, components: [email.lowercased()])
        }
        return nil
    }
}

/// What one profile lookup yields: the plan, and the identity behind it.
nonisolated struct ClaudeOAuthProfileInfo {
    let plan: ClaudePlanInfo?
    let accountFingerprint: String?
    let organizationID: String?
}

// MARK: - Claude Provider Client

/// Source-aware cache for the Anthropic OAuth usage endpoint.
/// The endpoint is aggressively rate-limited (HTTP 429 after only a couple of
/// requests per minute), so we serve a recent successful response if the
/// dashboard refreshes faster than `freshTTL`, and we fall back to the most
/// recent successful response whenever the live call fails transiently.
///
/// OAuth quota and local transcript snapshots intentionally share the Claude
/// provider ID, so the general snapshot store cannot identify their source.
/// This cache persists quota-only snapshots under its own key and validates
/// every candidate before use. That prevents transcript token totals from
/// contaminating the last-known-good quota path.
final class ClaudeOAuthResponseCache: @unchecked Sendable {
    static let shared = ClaudeOAuthResponseCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "claude.oauthQuotaSnapshot.v1"

    private static let accountCachesLock = NSLock()
    nonisolated(unsafe) private static var accountCaches: [ProviderAccountKey: ClaudeOAuthResponseCache] = [:]

    /// One cache per account. The primary account keeps `shared` and its
    /// persistence key; a secondary account persists under a slot-suffixed key
    /// and only ever migrates legacy snapshots filed under its own slot.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeOAuthResponseCache {
        guard !account.isPrimary else { return shared }
        accountCachesLock.lock()
        defer { accountCachesLock.unlock() }
        if let existing = accountCaches[account] { return existing }
        let cache = ClaudeOAuthResponseCache(
            persistenceKey: "\(defaultPersistenceKey).\(account.slot)",
            legacySnapshotLoader: {
                QuotaSnapshotStore.shared.loadSnapshots()
                    .first { $0.accountKey == account && $0.fetchState == .success }
            }
        )
        accountCaches[account] = cache
        return cache
    }

    /// Serve cached snapshot without touching the network if newer than this.
    private let freshTTL: TimeInterval
    /// Serve in-memory stale snapshot on transient failure within this window.
    /// Beyond it we hop to the disk-persisted snapshot via QuotaSnapshotStore.
    private let staleTTL: TimeInterval
    /// Hard cap on how old a disk-persisted snapshot can be before we give
    /// up and let the error surface. 24h is generous enough to ride out
    /// extended Anthropic outages while still surfacing a problem when
    /// something is genuinely broken for the user (expired creds, deleted
    /// keychain entry, etc.).
    private let diskMaxAge: TimeInterval
    private let defaults: UserDefaults
    private let persistenceKey: String
    private let legacySnapshotLoader: () -> QuotaSnapshot?

    private let lock = NSLock()
    private var stored: (snapshot: QuotaSnapshot, fetchedAt: Date)?
    /// The identity behind the token last profiled, keyed by a hash of that
    /// token. Process-lifetime only: the fingerprint that matters across
    /// launches is the one on the stored snapshot.
    private var identity: (tokenHash: String, fingerprint: String)?
    /// The endpoint routing UUID stays in memory and is never written to shared snapshots.
    private var organization: (tokenHash: String, id: String)?

    init(
        freshTTL: TimeInterval = 120,                  // 2 min
        staleTTL: TimeInterval = 4 * 60 * 60,          // 4 hours
        diskMaxAge: TimeInterval = 24 * 60 * 60,       // 24 hours
        defaults: UserDefaults? = nil,
        persistenceKey: String = ClaudeOAuthResponseCache.defaultPersistenceKey,
        legacySnapshotLoader: @escaping () -> QuotaSnapshot? = {
            QuotaSnapshotStore.shared.loadSnapshots()
                .first { $0.providerID == .claude && $0.fetchState == .success }
        }
    ) {
        self.freshTTL = freshTTL
        self.staleTTL = staleTTL
        self.diskMaxAge = diskMaxAge
        self.defaults = defaults
            ?? UserDefaults(suiteName: Self.appGroupID)
            ?? .standard
        self.persistenceKey = persistenceKey
        self.legacySnapshotLoader = legacySnapshotLoader
    }

    func isBackingOff(now: Date = Date()) -> Bool {
        guard let retryAt = defaults.object(forKey: persistenceKey + ".retryAfter") as? Date else { return false }
        return retryAt > now
    }

    func deferRequests(retryAfter: String?, now: Date = Date()) {
        let seconds = retryAfter.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        let retryDate = retryAfter.flatMap { formatter.date(from: $0) }
        let delay = max(120, seconds ?? retryDate?.timeIntervalSince(now) ?? 300)
        defaults.set(now.addingTimeInterval(delay), forKey: persistenceKey + ".retryAfter")
    }

    func fresh(now: Date = Date()) -> QuotaSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, now.timeIntervalSince(stored.fetchedAt) < freshTTL else {
            return nil
        }
        return stored.snapshot
    }

    /// The fingerprint already established for this exact token, if any. A
    /// token the CLI rotated, or one from a `/login` to another account, has
    /// a different hash and profiles again.
    func cachedFingerprint(forToken token: String) -> String? {
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        guard let identity, identity.tokenHash == hash else { return nil }
        return identity.fingerprint
    }

    func storeFingerprint(_ fingerprint: String, forToken token: String) {
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        identity = (hash, fingerprint)
    }

    func cachedOrganizationID(forToken token: String) -> String? {
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        guard let organization, organization.tokenHash == hash else { return nil }
        return organization.id
    }

    func storeOrganizationID(_ organizationID: String, forToken token: String) {
        guard UUID(uuidString: organizationID) != nil else { return }
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        organization = (hash, organizationID)
    }

    private static func tokenHash(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Last-known-good snapshot to serve when the live fetch fails for a
    /// transient reason. Layered fallback:
    ///   1. In-memory: most recent successful response from this process.
    ///   2. Disk: dedicated OAuth quota snapshot, stripped of bulky events.
    ///   3. Legacy disk: a validated OAuth snapshot from QuotaSnapshotStore,
    ///      used only to migrate installs that predate the dedicated cache.
    func staleFallback(now: Date = Date()) -> QuotaSnapshot? {
        lock.lock()
        if let stored, now.timeIntervalSince(stored.fetchedAt) < staleTTL {
            let snapshot = stored.snapshot
            lock.unlock()
            return snapshot
        }
        lock.unlock()

        if let disk = loadPersistedSnapshot(),
           now.timeIntervalSince(disk.fetchedAt) < diskMaxAge {
            return disk
        }

        guard let legacy = legacySnapshotLoader(),
              Self.isOAuthQuotaSnapshot(legacy),
              now.timeIntervalSince(legacy.fetchedAt) < diskMaxAge else {
            return nil
        }

        persist(Self.quotaOnlySnapshot(from: legacy))
        return legacy
    }

    func store(_ snapshot: QuotaSnapshot, now: Date = Date()) {
        guard Self.isOAuthQuotaSnapshot(snapshot) else { return }

        lock.lock()
        stored = (snapshot, now)
        lock.unlock()

        persist(Self.quotaOnlySnapshot(from: snapshot))
    }

    static func isOAuthQuotaSnapshot(_ snapshot: QuotaSnapshot) -> Bool {
        snapshot.providerID == .claude
            && snapshot.fetchState == .success
            && snapshot.windows.contains { window in
                window.hasExplicitLimit
                    && window.unit.trimmingCharacters(in: .whitespacesAndNewlines) == "%"
            }
    }

    private func loadPersistedSnapshot() -> QuotaSnapshot? {
        guard let data = defaults.data(forKey: persistenceKey) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(QuotaSnapshot.self, from: data),
              Self.isOAuthQuotaSnapshot(snapshot) else {
            defaults.removeObject(forKey: persistenceKey)
            return nil
        }
        return snapshot
    }

    private func persist(_ snapshot: QuotaSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        defaults.set(data, forKey: persistenceKey)
    }

    private static func quotaOnlySnapshot(from snapshot: QuotaSnapshot) -> QuotaSnapshot {
        QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: snapshot.windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }
}

private final class ClaudeTimeoutRaceState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    // Releasing this lock-protected state requires no actor hop. Explicit
    // isolation also avoids Swift 6.2's iOS Release optimizer crash in deinit.
    nonisolated deinit {}

    func resume(with value: Value) -> Bool {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return false
        }
        self.continuation = nil
        lock.unlock()

        continuation.resume(returning: value)
        return true
    }
}

private actor ClaudeLocalEventScanCoordinator {
    static let shared = ClaudeLocalEventScanCoordinator()

    private static let instancesLock = NSLock()
    nonisolated(unsafe) private static var instances: [ProviderAccountKey: ClaudeLocalEventScanCoordinator] = [:]

    /// Each account scans its own config folder, so each keeps its own
    /// in-flight task and cached buckets.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeLocalEventScanCoordinator {
        guard !account.isPrimary else { return shared }
        instancesLock.lock()
        defer { instancesLock.unlock() }
        if let existing = instances[account] { return existing }
        let coordinator = ClaudeLocalEventScanCoordinator()
        instances[account] = coordinator
        return coordinator
    }

    private var activeTask: Task<[UsageEvent], Never>?
    private var cachedEvents: [UsageEvent] = []
    private var cachedAt: Date?

    func cachedEvents(maxAge: TimeInterval, now: Date = Date()) -> [UsageEvent]? {
        guard let cachedAt, now.timeIntervalSince(cachedAt) < maxAge else {
            return nil
        }
        return cachedEvents
    }

    func startIfIdle(_ operation: @escaping @Sendable () async -> [UsageEvent]) -> Task<[UsageEvent], Never>? {
        guard activeTask == nil else {
            return nil
        }

        let task = Task {
            await operation()
        }
        activeTask = task

        Task {
            let events = await task.value
            finish(events: events)
        }

        return task
    }

    private func finish(events: [UsageEvent]) {
        cachedEvents = events
        cachedAt = Date()
        activeTask = nil
    }
}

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

private struct ClaudeCodeLocalStateReader: @unchecked Sendable {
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

// MARK: - Fetch Error

public enum ProviderFetchError: LocalizedError {
    case notConfigured
    case invalidCredential
    case credentialExpired(String)
    case networkError(underlying: Error)
    case parsingError(String)
    case rateLimited
    case unknown

    public var errorDescription: String? {
        switch self {
        case .notConfigured:          return "Provider not configured."
        case .invalidCredential:      return "Invalid API key or session."
        case .credentialExpired(let msg):
            return msg
        case .networkError(let e):    return "Network error: \(e.localizedDescription)"
        case .parsingError(let msg):  return "Parse error: \(msg)"
        case .rateLimited:            return "Rate limited. Try again later."
        case .unknown:                return "An unknown error occurred."
        }
    }
}

extension ProviderFetchError {
    var shouldRecoverClaudeOAuthFromKeychain: Bool {
        switch self {
        case .invalidCredential:
            return true
        case .notConfigured, .credentialExpired, .networkError, .parsingError, .rateLimited, .unknown:
            return false
        }
    }

    /// True when the failure means "these credentials no longer work" rather
    /// than "the response did not parse". The browser meter store persists
    /// failures as text, so the kind has to be recoverable from the error
    /// before it is flattened, or a dead session gets reported as a layout
    /// change the user cannot act on.
    var isCredentialFailure: Bool {
        switch self {
        case .credentialExpired, .invalidCredential:
            return true
        case .notConfigured, .networkError, .parsingError, .rateLimited, .unknown:
            return false
        }
    }
}

// MARK: - Ollama Cloud Provider Client

/// Keeps the Ollama weekly reset date stable across syncs. The settings page
/// only exposes a coarse relative countdown ("Sessions resume in 5 days"), so
/// recomputing `now + N days` on every sync would creep the displayed reset
/// forward; within one limit episode the first computed date wins.
enum OllamaWeeklyResetStore {
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let resetDateKey = "ollama.weeklyReset.date"
    private static let monthlyResetDateKey = "ollama.monthlyReset.date"
    private static let sameEpisodeTolerance: TimeInterval = 1.5 * 86_400
    /// Free accounts expose "Resets in N weeks", which jumps by ~7 days when
    /// the countdown ticks. Keep the first computed date while the candidate
    /// is still inside that week-sized band.
    private static let monthlySameEpisodeTolerance: TimeInterval = 10 * 86_400

    static func stabilizedResetDate(
        candidate: Date,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Date {
        stabilize(
            candidate: candidate,
            now: now,
            defaults: overrideDefaults,
            key: resetDateKey,
            tolerance: sameEpisodeTolerance
        )
    }

    static func stabilizedMonthlyResetDate(
        candidate: Date,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Date {
        stabilize(
            candidate: candidate,
            now: now,
            defaults: overrideDefaults,
            key: monthlyResetDateKey,
            tolerance: monthlySameEpisodeTolerance
        )
    }

    private static func stabilize(
        candidate: Date,
        now: Date,
        defaults overrideDefaults: UserDefaults?,
        key: String,
        tolerance: TimeInterval
    ) -> Date {
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        if let stored = defaults.object(forKey: key) as? Date,
           stored > now,
           abs(stored.timeIntervalSince(candidate)) <= tolerance {
            return stored
        }
        defaults.set(candidate, forKey: key)
        return candidate
    }
}

public struct OllamaProviderClient: ProviderClient {
    public let providerID: ProviderID = .ollama

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let credentials, !credentials.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let rawCookie = credentials.normalizedAccessToken
            ?? credentials.extraFields?["ollamaCookie"]
            ?? credentials.accountIdentifier

        guard let rawCookie = rawCookie?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCookie.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let sessionCookie = normalizeCookie(rawCookie)
        let customURLString = credentials.customEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointURL = (customURLString?.isEmpty == false ? URL(string: customURLString!) : nil)
            ?? URL(string: "https://ollama.com/settings")!

        var request = URLRequest(url: endpointURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: NSError(domain: "OllamaProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response from ollama.com"]))
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 || httpResponse.url?.path.contains("/login") == true {
            throw ProviderFetchError.credentialExpired("Ollama session cookie expired or invalid. Please update in settings.")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw ProviderFetchError.parsingError("HTTP \(httpResponse.statusCode) from ollama.com")
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw ProviderFetchError.parsingError("Unable to decode Ollama response HTML")
        }

        return try parseOllamaSettingsHTML(html, fetchedAt: Date())
    }

    private func normalizeCookie(_ input: String) -> String {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Cookie:") {
            trimmed = trimmed.replacingOccurrences(of: "Cookie:", with: "").trimmingCharacters(in: .whitespaces)
        }
        if trimmed.contains("__Secure-session=") {
            return trimmed
        }
        return "__Secure-session=\(trimmed)"
    }

    private struct ExtractedMetric {
        let percent: Double
        let resetDate: Date?
        let resetDescription: String?
    }

    /// A dollar-denominated monthly meter ("$0 of $60 used") shown on newer
    /// paid Ollama settings pages in place of the legacy percent meters.
    private struct ExtractedDollarMetric {
        let used: Double
        let total: Double
        let resetDate: Date?
        let resetDescription: String?
    }

    private struct WeeklyLimitBanner {
        let resumeDate: Date?
    }

    func parseOllamaSettingsHTML(
        _ html: String,
        fetchedAt: Date,
        defaults: UserDefaults? = nil
    ) throws -> QuotaSnapshot {
        if html.contains("Sign in to Ollama") || (html.contains("/login") && !looksLikeSignedInOllamaSettings(html)) {
            throw ProviderFetchError.credentialExpired("Ollama session cookie expired or invalid. Please update in settings.")
        }

        var windows: [QuotaWindow] = []

        let (sessionChunk, weeklyChunk, includedChunk, monthlyChunk) = extractSections(from: html)
        let renderedText = normalizedRenderedText(from: html)
        let (renderedSessionChunk, renderedWeeklyChunk, renderedIncludedChunk, renderedMonthlyChunk) = extractSections(from: renderedText)
        // The weekly-limit banner sits between the two usage headings, so it is
        // detected once against the whole usage region and attributed to the
        // weekly window rather than whichever chunk it happens to land in.
        let banner = parseWeeklyLimitBanner(
            in: (sessionChunk ?? "") + (weeklyChunk ?? ""),
            now: fetchedAt
        ) ?? parseWeeklyLimitBanner(
            in: (renderedSessionChunk ?? "") + (renderedWeeklyChunk ?? ""),
            now: fetchedAt
        )

        // Newer paid pages ("Included usage Pro") replace the legacy percent
        // meters with a single monthly dollar budget: "Monthly usage
        // $0 of $60 used". Parse it first so it wins over any stale
        // Session/Weekly percent meters, which remain the fallback for
        // pages that still expose them.
        let monthlyDollarMetric = (monthlyChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (renderedMonthlyChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (includedChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (renderedIncludedChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
        if let monthlyDollarMetric {
            var resetDate = monthlyDollarMetric.resetDate
            if let candidate = resetDate {
                resetDate = OllamaWeeklyResetStore.stabilizedMonthlyResetDate(
                    candidate: candidate,
                    now: fetchedAt,
                    defaults: defaults
                )
            }
            windows.append(
                QuotaWindow(
                    label: "Monthly usage",
                    windowKind: .monthly,
                    used: monthlyDollarMetric.used,
                    total: monthlyDollarMetric.total,
                    resetDate: resetDate,
                    unit: "USD",
                    subtitle: monthlyDollarMetric.resetDescription ?? "Monthly included usage"
                )
            )
        }

        if let sessionChunk {
            let cleanedChunk = banner == nil ? sessionChunk : removingWeeklyBannerPhrases(from: sessionChunk)
            let sessionMetric = parseMetricFromChunk(cleanedChunk, isWeekly: false, now: fetchedAt)
            let renderedSessionMetric = renderedSessionChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: false, now: fetchedAt)
            }
            if let sessionMetric = sessionMetric ?? renderedSessionMetric {
                var resetDate = sessionMetric.resetDate ?? renderedSessionMetric?.resetDate
                var resetDescription = sessionMetric.resetDescription ?? renderedSessionMetric?.resetDescription
                if banner != nil, let candidate = resetDate, candidate.timeIntervalSince(fetchedAt) >= 86_400 {
                    resetDate = nil
                    resetDescription = nil
                }
                windows.append(
                    QuotaWindow(
                        label: "Session usage",
                        windowKind: .session,
                        used: sessionMetric.percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: resetDescription ?? (banner == nil ? "5-hour sliding window" : "Blocked until weekly reset")
                    )
                )
            }
        }

        if let weeklyChunk {
            let weeklyMetric = parseMetricFromChunk(weeklyChunk, isWeekly: true, now: fetchedAt)
            let renderedWeeklyMetric = renderedWeeklyChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: true, now: fetchedAt)
            }
            if let percent = weeklyMetric?.percent ?? renderedWeeklyMetric?.percent ?? (banner == nil ? nil : 100) {
                var resetDate = weeklyMetric?.resetDate ?? renderedWeeklyMetric?.resetDate
                var subtitle = weeklyMetric?.resetDescription
                    ?? renderedWeeklyMetric?.resetDescription
                    ?? "Weekly rolling window"
                if let banner {
                    resetDate = banner.resumeDate ?? resetDate
                    subtitle = "Weekly limit reached"
                }
                if let candidate = resetDate {
                    resetDate = OllamaWeeklyResetStore.stabilizedResetDate(candidate: candidate, now: fetchedAt, defaults: defaults)
                }
                windows.append(
                    QuotaWindow(
                        label: "Weekly usage",
                        windowKind: .weekly,
                        used: percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: subtitle
                    )
                )
            }
        }

        let hasMonthlyDollarMeter = windows.contains { $0.windowKind == .monthly }
        let parsedPaidMeter = windows.contains { $0.windowKind == .session || $0.windowKind == .weekly }
        if !parsedPaidMeter, !hasMonthlyDollarMeter, let includedChunk {
            let includedMetric = parseMetricFromChunk(includedChunk, isWeekly: false, now: fetchedAt)
            let renderedIncludedMetric = renderedIncludedChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: false, now: fetchedAt)
            }
            if let includedMetric = includedMetric ?? renderedIncludedMetric {
                var resetDate = includedMetric.resetDate ?? renderedIncludedMetric?.resetDate
                let subtitle = includedMetric.resetDescription
                    ?? renderedIncludedMetric?.resetDescription
                    ?? "Monthly included usage"
                if let candidate = resetDate {
                    resetDate = OllamaWeeklyResetStore.stabilizedMonthlyResetDate(
                        candidate: candidate,
                        now: fetchedAt,
                        defaults: defaults
                    )
                }
                windows.append(
                    QuotaWindow(
                        label: "Free usage",
                        windowKind: .monthly,
                        used: includedMetric.percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: subtitle
                    )
                )
            }
        }

        guard !windows.isEmpty else {
            if html.contains("Sign in") || html.contains("Log in") {
                throw ProviderFetchError.credentialExpired("Ollama session cookie expired. Please update in settings.")
            }
            throw ProviderFetchError.parsingError("Could not find Session, Weekly, Free, or Monthly usage on ollama.com/settings")
        }

        return QuotaSnapshot(
            providerID: .ollama,
            displayName: "Ollama",
            planName: extractOllamaPlanName(from: html, renderedText: renderedText),
            windows: windows,
            stats: [],
            balances: [],
            signals: [],
            events: [],
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }

    private func extractSections(from html: String) -> (session: String?, weekly: String?, included: String?, monthly: String?) {
        let sessionRange = rangeOfUsageHeading("Session usage", in: html)
        let weeklyRange = rangeOfUsageHeading("Weekly usage", in: html)
        let includedRange = rangeOfUsageHeading("Included usage", in: html)
            ?? rangeOfUsageHeading("Free usage", in: html)
        let monthlyRange = rangeOfUsageHeading("Monthly usage", in: html)

        func forwardChunk(from start: String.Index) -> String {
            var end = html.index(start, offsetBy: min(1000, html.distance(from: start, to: html.endIndex)))
            if let modelsRange = html.range(of: "Models used", options: .caseInsensitive, range: start..<html.endIndex) {
                end = min(end, modelsRange.lowerBound)
            }
            return String(html[start..<end])
        }

        var sessionChunk: String? = nil
        var weeklyChunk: String? = nil
        var includedChunk: String? = nil
        var monthlyChunk: String? = nil

        if let sRange = sessionRange {
            if let wRange = weeklyRange, wRange.lowerBound > sRange.lowerBound {
                sessionChunk = String(html[sRange.lowerBound..<wRange.lowerBound])
            } else {
                sessionChunk = forwardChunk(from: sRange.lowerBound)
            }
        }

        if let wRange = weeklyRange {
            weeklyChunk = forwardChunk(from: wRange.lowerBound)
        }

        if let iRange = includedRange {
            includedChunk = forwardChunk(from: iRange.lowerBound)
        }
        if let mRange = monthlyRange {
            monthlyChunk = forwardChunk(from: mRange.lowerBound)
        }
        return (sessionChunk, weeklyChunk, includedChunk, monthlyChunk)
    }

    private func looksLikeSignedInOllamaSettings(_ html: String) -> Bool {
        html.localizedCaseInsensitiveContains("Session usage")
            || html.localizedCaseInsensitiveContains("Weekly usage")
            || html.localizedCaseInsensitiveContains("Included usage")
            || html.localizedCaseInsensitiveContains("Monthly usage")
            || rangeOfUsageHeading("Free usage", in: html) != nil
    }

    private func extractOllamaPlanName(from html: String, renderedText: String) -> String? {
        let source = renderedText.isEmpty ? html : renderedText
        guard let groups = firstMatchGroups(
            in: source,
            pattern: #"(?:Included usage|Cloud usage)\s+(Free|Pro|Plus|Max|Team|Enterprise)\b"#
        ), let name = groups.first else {
            return nil
        }
        return name
    }

    /// Headings like "Free usage" also appear inside sentences ("Free usage credits").
    /// Only treat a match as a meter landmark when it is not the prefix of a longer phrase.
    private func rangeOfUsageHeading(_ heading: String, in html: String) -> Range<String.Index>? {
        var searchStart = html.startIndex
        while searchStart < html.endIndex {
            guard let range = html.range(of: heading, options: .caseInsensitive, range: searchStart..<html.endIndex) else {
                return nil
            }
            if isStandaloneUsageHeading(after: range.upperBound, in: html) {
                return range
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private func isStandaloneUsageHeading(after: String.Index, in html: String) -> Bool {
        var idx = after
        while idx < html.endIndex, html[idx].isWhitespace {
            html.formIndex(after: &idx)
        }
        guard idx < html.endIndex else { return true }
        let ch = html[idx]
        if ch == "<" || ch == "%" || ch.isNumber || ch == "." || ch == ":" {
            return true
        }
        if ch.isLetter {
            return false
        }
        return true
    }

    private func normalizedRenderedText(from html: String) -> String {
        var text = html
        for pattern in [#"<!--[\s\S]*?-->"#, #"<[^>]+>"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        }
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&middot;", with: " ")
        guard let whitespace = try? NSRegularExpression(pattern: #"\s+"#) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return whitespace.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func parseWeeklyLimitBanner(in usageRegion: String, now: Date) -> WeeklyLimitBanner? {
        var resumeDate: Date? = nil
        var resumeIsMultiDay = false
        if let groups = firstMatchGroups(in: usageRegion, pattern: #"[Ss]essions?\s+resume\s+in\s+([0-9]+)\s*(days?|d\b|hours?|hrs?|h\b)"#),
           groups.count == 2,
           let value = Double(groups[0]) {
            let interval = value * (groups[1].lowercased().hasPrefix("d") ? 86_400 : 3_600)
            resumeDate = now.addingTimeInterval(interval)
            resumeIsMultiDay = interval >= 86_400
        }
        if usageRegion.localizedCaseInsensitiveContains("Weekly limit reached") {
            return WeeklyLimitBanner(resumeDate: resumeDate)
        }
        // A "session" that resumes in a day or more is the weekly block; the
        // real session window is a 5-hour slide.
        return resumeIsMultiDay ? WeeklyLimitBanner(resumeDate: resumeDate) : nil
    }

    private func removingWeeklyBannerPhrases(from chunk: String) -> String {
        var cleaned = chunk
        for pattern in [
            #"[Ww]eekly\s+limit\s+reached"#,
            #"[Ss]essions?\s+resume\s+in\s+[0-9]+\s*(?:days?|d\b|hours?|hrs?|h\b)"#
        ] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
        }
        return cleaned
    }

    /// Parses a dollar-denominated monthly budget such as "$0 of $60 used"
    /// (with optional thousands separators) plus an optional reset countdown.
    private func parseMonthlyDollarMetric(from chunk: String, now: Date) -> ExtractedDollarMetric? {
        guard let groups = firstMatchGroups(
            in: chunk,
            pattern: #"\$([0-9][0-9,.]*)\s*of\s*\$([0-9][0-9,.]*)"#
        ),
        groups.count == 2,
        let used = Double(groups[0].replacingOccurrences(of: ",", with: "")),
        let total = Double(groups[1].replacingOccurrences(of: ",", with: "")),
        total > 0,
        used >= 0
        else {
            return nil
        }

        let countdown = parseResetCountdown(in: chunk, now: now)
        return ExtractedDollarMetric(
            used: min(used, total),
            total: total,
            resetDate: countdown.date,
            resetDescription: countdown.description
        )
    }

    /// Extracts a relative reset countdown ("Resets in 3 days") into an
    /// absolute date and the compact subtitle the meter displays.
    private func parseResetCountdown(in chunk: String, now: Date) -> (date: Date?, description: String?) {
        var resetDate: Date? = nil
        var resetDesc: String? = nil

        if let resumeMatch = firstMatch(in: chunk, pattern: #"(?:[Ss]essions?\s+resume\s+in\s+([0-9]+)\s*(?:days?|d))"#) {
            if let days = Double(resumeMatch) {
                resetDate = now.addingTimeInterval(days * 86400)
                resetDesc = "Resumes in \(Int(days))d"
            }
        } else if let resumeMatch = firstMatch(in: chunk, pattern: #"(?:[Ss]essions?\s+resume\s+in\s+([0-9]+)\s*(?:hours?|hrs?|h))"#) {
            if let hours = Double(resumeMatch) {
                resetDate = now.addingTimeInterval(hours * 3600)
                resetDesc = "Resumes in \(Int(hours))h"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:minutes?|mins?|m\b))"#) {
            if let minutes = Double(resetMatch) {
                resetDate = now.addingTimeInterval(minutes * 60)
                resetDesc = "Resets in \(Int(minutes))m"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:hours?|hrs?|h))"#) {
            if let hours = Double(resetMatch) {
                resetDate = now.addingTimeInterval(hours * 3600)
                resetDesc = "Resets in \(Int(hours))h"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:weeks?|w\b))"#) {
            if let weeks = Double(resetMatch) {
                resetDate = now.addingTimeInterval(weeks * 7 * 86400)
                resetDesc = "Resets in \(Int(weeks))w"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:days?|d))"#) {
            if let days = Double(resetMatch) {
                resetDate = now.addingTimeInterval(days * 86400)
                resetDesc = "Resets in \(Int(days))d"
            }
        }

        return (resetDate, resetDesc)
    }

    private func parseMetricFromChunk(_ chunk: String, isWeekly: Bool, now: Date) -> ExtractedMetric? {
        var percent: Double? = nil

        if isWeekly && (chunk.localizedCaseInsensitiveContains("Limit reached") || chunk.localizedCaseInsensitiveContains("100% used")) {
            percent = 100.0
        } else if let ariaNow = firstMatch(in: chunk, pattern: #"aria-valuenow="([0-9]+(?:\.[0-9]+)?)""#) {
            percent = Double(ariaNow)
        } else if let ariaMatch = firstMatch(in: chunk, pattern: #"aria-label="[^"]*?([0-9]+(?:\.[0-9]+)?)\s*%[^"]*""#) {
            percent = Double(ariaMatch)
        } else if let widthStr = firstMatch(in: chunk, pattern: #"(?<![-\w])width:\s*([0-9]+(?:\.[0-9]+)?)\s*%"#) {
            percent = Double(widthStr)
        } else if let pctStr = firstMatch(in: chunk, pattern: #"([0-9]+(?:\.[0-9]+)?)\s*%\s*used"#) {
            percent = Double(pctStr)
        } else if let pctStr = firstMatch(in: String(chunk.prefix(300)), pattern: #"(?<=[>\s])([0-9]+(?:\.[0-9]+)?)\s*%"#) {
            // Last resort: a bare percentage, and only near the usage heading
            // the chunk starts with — never from deep, unrelated markup.
            percent = Double(pctStr)
        }

        guard let percent else { return nil }

        let countdown = parseResetCountdown(in: chunk, now: now)

        return ExtractedMetric(
            percent: min(max(percent, 0), 100),
            resetDate: countdown.date,
            resetDescription: countdown.description
        )
    }

    private func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange) else {
            return nil
        }
        if match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
        } else if let range = Range(match.range(at: 0), in: text) {
            return String(text[range])
        }
        return nil
    }

    private func firstMatchGroups(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange) else {
            return nil
        }
        var groups: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            groups.append(String(text[range]))
        }
        return groups
    }
}

// MARK: - OpenRouter Provider Client

/// OpenRouter API response structures for the /api/v1/auth/key endpoint
/// See: https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key
struct OpenRouterKeyResponse: Codable {
    let data: OpenRouterKeyData?
}

struct OpenRouterKeyData: Codable {
    let label: String?
    let usage: Double?        // Total USD spent
    let limit: Double?        // USD limit (null = unlimited)
    let limitRemaining: Double?
    /// `daily`, `weekly` or `monthly`; `nil` for a limit that never resets.
    let limitReset: String?
    let usageDaily: Double?
    let usageWeekly: Double?
    let usageMonthly: Double?
    let isFreeTier: Bool?
    let isManagementKey: Bool?
    /// The older name for `isManagementKey`.
    let isProvisioningKey: Bool?
    let rateLimit: OpenRouterRateLimit?

    init(
        label: String? = nil,
        usage: Double? = nil,
        limit: Double? = nil,
        limitRemaining: Double? = nil,
        limitReset: String? = nil,
        usageDaily: Double? = nil,
        usageWeekly: Double? = nil,
        usageMonthly: Double? = nil,
        isFreeTier: Bool? = nil,
        isManagementKey: Bool? = nil,
        isProvisioningKey: Bool? = nil,
        rateLimit: OpenRouterRateLimit? = nil
    ) {
        self.label = label
        self.usage = usage
        self.limit = limit
        self.limitRemaining = limitRemaining
        self.limitReset = limitReset
        self.usageDaily = usageDaily
        self.usageWeekly = usageWeekly
        self.usageMonthly = usageMonthly
        self.isFreeTier = isFreeTier
        self.isManagementKey = isManagementKey
        self.isProvisioningKey = isProvisioningKey
        self.rateLimit = rateLimit
    }

    enum CodingKeys: String, CodingKey {
        case label
        case usage
        case limit
        case limitRemaining = "limit_remaining"
        case limitReset = "limit_reset"
        case usageDaily = "usage_daily"
        case usageWeekly = "usage_weekly"
        case usageMonthly = "usage_monthly"
        case isFreeTier = "is_free_tier"
        case isManagementKey = "is_management_key"
        case isProvisioningKey = "is_provisioning_key"
        case rateLimit = "rate_limit"
    }
}

struct OpenRouterRateLimit: Codable {
    let requests: Int?
    let interval: String?
}

/// `GET /api/v1/credits`: everything bought and spent on the account. Only a
/// management key may read it.
struct OpenRouterCreditsResponse: Codable {
    let data: OpenRouterCredits?
}

struct OpenRouterCredits: Codable, Equatable {
    let totalCredits: Double
    let totalUsage: Double

    enum CodingKeys: String, CodingKey {
        case totalCredits = "total_credits"
        case totalUsage = "total_usage"
    }
}

enum OpenRouterCredentialField {
    /// The total credit the user loaded, stored in the same field as
    /// DeepSeek's and Meta's top-up totals
    /// (`SpendProviderCredentialField.manualTopUpTotal`).
    static let creditLoaded = "manualTopUpTotal"
    /// An optional management key, used only to read `/api/v1/credits`.
    static let managementKey = "openRouterManagementKey"
}

/// What `/api/v1/credits` said, if it was asked.
enum OpenRouterCreditsReading: Equatable {
    /// No management key to ask with.
    case unavailable
    case read(OpenRouterCredits)
    /// OpenRouter refused the management key.
    case rejected
    /// The request failed or returned something unreadable.
    case failed
}

/// Turns OpenRouter's key and credit readings into meters.
///
/// Prepaid credit leads, as a "Credit used" meter like DeepSeek's and
/// Cerebras's: exact and account-wide from `/credits` when a management key
/// can read it, or else this key's spend against the credit the user says
/// they loaded. A key with its own spending cap gets a meter for the cap's
/// current period.
enum OpenRouterSnapshotBuilder {
    static func snapshot(
        key: OpenRouterKeyData,
        credits: OpenRouterCreditsReading,
        creditLoaded: Double?,
        now: Date = Date()
    ) -> QuotaSnapshot {
        let usage = max(key.usage ?? 0, 0)
        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []
        var stats: [QuotaStat] = []
        var signals: [QuotaSignal] = []

        let creditsNote: String? = switch credits {
        case .rejected: "OpenRouter refused the management key"
        case .failed: "OpenRouter credits were unavailable"
        case .unavailable, .read: nil
        }

        if case .read(let account) = credits, account.totalCredits > 0 {
            let used = max(account.totalUsage, 0)
            windows.append(QuotaWindow(
                label: "Credit used",
                windowKind: .custom,
                used: used,
                total: account.totalCredits,
                unit: "USD",
                subtitle: "Official OpenRouter account credits"
            ))
            balances.append(QuotaBalance(
                label: "Credit remaining",
                amount: max(account.totalCredits - used, 0),
                unit: "USD",
                subtitle: "Official OpenRouter account credits"
            ))
        } else if let creditLoaded, creditLoaded > 0 {
            let subtitle = creditsNote.map { "\($0); using the credit you entered" }
                ?? "Credit you loaded minus this key's spend"
            windows.append(QuotaWindow(
                label: "Credit used",
                windowKind: .custom,
                used: usage,
                total: creditLoaded,
                unit: "USD",
                subtitle: subtitle
            ))
            balances.append(QuotaBalance(
                label: "Credit remaining",
                amount: max(creditLoaded - usage, 0),
                unit: "USD",
                subtitle: subtitle
            ))
        }

        if let limit = key.limit, limit > 0 {
            let period = OpenRouterLimitPeriod(key.limitReset)
            let remaining = key.limitRemaining.map { min(max($0, 0), limit) }
            // `usage` never resets, so a resetting cap reads its own period.
            let periodUsage = period.usage(in: key) ?? usage
            windows.append(QuotaWindow(
                label: "Key limit",
                windowKind: period.windowKind,
                used: remaining.map { limit - $0 } ?? min(periodUsage, limit),
                total: limit,
                resetDate: period.nextReset(after: now),
                unit: "USD",
                subtitle: period.subtitle
            ))
            balances.append(QuotaBalance(
                label: "Key limit remaining",
                amount: remaining ?? max(limit - periodUsage, 0),
                unit: "USD",
                subtitle: "Spending cap on this API key"
            ))
        }

        if windows.isEmpty {
            windows.append(QuotaWindow(
                label: "Total spend",
                windowKind: .monthly,
                used: usage,
                total: nil,
                resetDate: nil,
                unit: "USD",
                subtitle: creditsNote ?? "Official OpenRouter API"
            ))
        }

        // OpenRouter's usage periods are UTC, and its weeks start on Monday.
        let periodStats: [(String, Double?, String)] = [
            ("Today", key.usageDaily, "This key, current UTC day"),
            ("This week", key.usageWeekly, "This key, current UTC week"),
            ("This month", key.usageMonthly, "This key, current UTC month")
        ]
        for (label, value, subtitle) in periodStats {
            if let value {
                stats.append(QuotaStat(label: label, value: max(value, 0), unit: "USD", subtitle: subtitle))
            }
        }
        if !stats.isEmpty {
            stats.append(QuotaStat(label: "All time", value: usage, unit: "USD", subtitle: "This key"))
        }

        // The legacy field is documented to always report -1 now.
        if let rateLimit = key.rateLimit, let requests = rateLimit.requests, requests > 0,
           let interval = rateLimit.interval {
            stats.append(
                QuotaStat(
                    label: "Rate limit",
                    value: Double(requests),
                    unit: "req / \(interval)",
                    subtitle: "API rate limit"
                )
            )
        }

        // Add free tier signal if applicable
        if key.isFreeTier == true {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Free tier",
                    message: "This key is on the OpenRouter free tier",
                    severity: .info
                )
            )
        }

        // Determine plan name
        // Sanitize label to avoid displaying API keys - use "API Credits" if label contains key material
        let safeLabel = key.label?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        let isLikelyAPIKey = safeLabel?.hasPrefix("sk-") == true || safeLabel?.hasPrefix("sk-or-") == true
        let planName: String? = (isLikelyAPIKey || safeLabel?.isEmpty == true) ? "API Credits" : safeLabel

        return QuotaSnapshot(
            providerID: .openrouter,
            displayName: ProviderID.openrouter.snapshotDisplayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: [],
            analyticsBuckets: [],
            fetchState: .success,
            fetchedAt: now
        )
    }
}

/// How often an OpenRouter key's spending cap starts over: at midnight UTC,
/// with weeks running Monday to Sunday.
private enum OpenRouterLimitPeriod {
    case daily
    case weekly
    case monthly
    case never

    init(_ rawValue: String?) {
        switch rawValue?.lowercased() {
        case "daily": self = .daily
        case "weekly": self = .weekly
        case "monthly": self = .monthly
        default: self = .never
        }
    }

    var windowKind: QuotaWindowKind {
        switch self {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .never: .custom
        }
    }

    var subtitle: String {
        switch self {
        case .daily: "Daily spending cap on this API key"
        case .weekly: "Weekly spending cap on this API key"
        case .monthly: "Monthly spending cap on this API key"
        case .never: "Spending cap on this API key"
        }
    }

    func usage(in key: OpenRouterKeyData) -> Double? {
        switch self {
        case .daily: key.usageDaily
        case .weekly: key.usageWeekly
        case .monthly: key.usageMonthly
        case .never: key.usage
        }
    }

    func nextReset(after now: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        guard let utc = TimeZone(identifier: "UTC") else { return nil }
        calendar.timeZone = utc
        switch self {
        case .daily:
            return calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime)
        case .weekly:
            // Weekday 2 is Monday in the Gregorian calendar.
            return calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0, weekday: 2), matchingPolicy: .nextTime)
        case .monthly:
            return calendar.nextDate(after: now, matching: DateComponents(day: 1, hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime)
        case .never:
            return nil
        }
    }
}

public struct OpenRouterProviderClient: ProviderClient {
    public let providerID: ProviderID = .openrouter
    private let session: URLSession

    /// Always openrouter.ai: the management key never goes to a custom
    /// endpoint.
    private static let creditsURL = URL(string: "https://openrouter.ai/api/v1/credits")!

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let token = credentials?.normalizedAccessToken, !token.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let endpoint = credentials?.normalizedCustomEndpoint ?? "https://openrouter.ai/api/v1/auth/key"
        guard let url = URL(string: endpoint) else {
            throw ProviderFetchError.parsingError("Invalid OpenRouter endpoint URL")
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: URLError(.badServerResponse))
        }

        // Handle rate limiting
        if http.statusCode == 429 {
            throw ProviderFetchError.rateLimited
        }

        // Handle authentication errors
        if http.statusCode == 401 || http.statusCode == 403 {
            throw ProviderFetchError.credentialExpired("OpenRouter rejected the API key.")
        }

        guard (200..<300).contains(http.statusCode) else {
            throw ProviderFetchError.parsingError("OpenRouter returned HTTP \(http.statusCode)")
        }

        guard data.count <= 1_048_576 else {
            throw ProviderFetchError.parsingError("OpenRouter returned an unexpectedly large response")
        }

        let keyResponse: OpenRouterKeyResponse
        do {
            keyResponse = try JSONDecoder().decode(OpenRouterKeyResponse.self, from: data)
        } catch {
            if let responseString = String(data: data, encoding: .utf8) {
                print("[OpenRouter] Raw response: \(responseString)")
                if responseString.contains("error") || responseString.contains("Error") {
                    throw ProviderFetchError.parsingError("OpenRouter error: \(responseString)")
                }
            }
            throw ProviderFetchError.parsingError("OpenRouter returned unparseable data")
        }

        guard let keyData = keyResponse.data else {
            throw ProviderFetchError.parsingError("OpenRouter response missing 'data' field")
        }

        let fields = credentials?.extraFields ?? [:]
        let credits = await fetchCredits(
            managementKey: managementKey(apiKey: token, keyData: keyData, fields: fields)
        )
        return OpenRouterSnapshotBuilder.snapshot(
            key: keyData,
            credits: credits,
            creditLoaded: fields[OpenRouterCredentialField.creditLoaded]
                .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) },
            now: Date()
        )
    }

    /// The key that may read `/credits`: a management key saved for it, or
    /// the API key itself when that is one.
    private func managementKey(
        apiKey: String,
        keyData: OpenRouterKeyData,
        fields: [String: String]
    ) -> String? {
        if let saved = fields[OpenRouterCredentialField.managementKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        if keyData.isManagementKey == true || keyData.isProvisioningKey == true {
            return apiKey
        }
        return nil
    }

    private func fetchCredits(managementKey: String?) async -> OpenRouterCreditsReading {
        guard let managementKey else { return .unavailable }

        var request = URLRequest(url: Self.creditsURL, timeoutInterval: 15)
        request.setValue("Bearer \(managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .failed
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            return .rejected
        }
        guard (200..<300).contains(http.statusCode),
              data.count <= 1_048_576,
              let credits = (try? JSONDecoder().decode(OpenRouterCreditsResponse.self, from: data))?.data else {
            return .failed
        }
        return .read(credits)
    }
}
