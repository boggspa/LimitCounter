import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Grok Provider

/// Mirrors TaskWraith's `GrokUsageSnapshot` bridge shape.
///
/// The bridge originally reported the older SuperGrok subscription-credit
/// meter (`creditsUsedPercent`). Grok's `/usage` screen now reports a weekly
/// quota, so the decoder accepts both the new weekly fields and the legacy
/// credit fields until every installed TaskWraith build has moved over.
// MARK: - GrokCLIUsageAccess

#if os(macOS)
struct GrokCLIUsageAccess {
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

struct GrokTerminalQueryState {
    var answeredCursorPosition = false
    var answeredXtermVersion = false
    var answeredPrimaryAttributes = false
    var answeredSecondaryAttributes = false
}

func runGrokUsageProbe(binaryURL: URL, grokHomeURL: URL) -> GrokUsageSnapshot? {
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

func hasFullGrokUsageScreen(_ text: String) -> Bool {
    let compact = text
        .lowercased()
        .replacingOccurrences(of: #"[\s\u{00A0}]"#, with: "", options: .regularExpression)
    return compact.contains("weeklylimit:")
        || compact.contains("creditsused:")
        || compact.contains("nextreset:")
}

func respondToGrokTerminalQueries(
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

func writePTYString(_ string: String, to fd: Int32) {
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
