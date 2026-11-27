import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Muse Code subscription CLI metering (`muse` → /usage)

/// The Muse Code subscription meters as reported by the local CLI. The CLI
/// talks to Meta's own API with the user's OAuth session, so unlike the
/// console scrape it carries no anti-abuse risk and can be polled far more
/// often. It also reports a reset for the rolling *current* window, which the
/// console page does not expose.
public struct MuseCliSubscriptionReading: Sendable, Equatable, Codable {
    public let planName: String?
    public let currentUsedPercent: Double?
    public let currentResetAt: Date?
    public let weeklyUsedPercent: Double?
    public let weeklyResetAt: Date?

    public init(
        planName: String?,
        currentUsedPercent: Double?,
        currentResetAt: Date?,
        weeklyUsedPercent: Double?,
        weeklyResetAt: Date?
    ) {
        self.planName = planName
        self.currentUsedPercent = currentUsedPercent
        self.currentResetAt = currentResetAt
        self.weeklyUsedPercent = weeklyUsedPercent
        self.weeklyResetAt = weeklyResetAt
    }

    public var isEmpty: Bool {
        currentUsedPercent == nil && weeklyUsedPercent == nil
    }
}

/// Parses the `/usage` screen of the Muse TUI.
///
/// The TUI paints with cursor positioning rather than spaces, so a partial
/// redraw arrives as `Subscription·MuseCodeHighUsageCurrent14%used·Resets…`
/// while a full redraw keeps the spacing. Every match therefore runs against
/// the *whitespace-stripped* text, which is identical in both cases.
nonisolated enum MuseCliUsageParser {
    /// ESC is embedded as a Swift escape rather than a regex escape: ICU
    /// understands `\\uHHHH` but not Swift's `\\u{...}`, and a literal control
    /// byte in source would be invisible to the next reader.
    private static let escape = "\u{001B}"

    static func stripANSI(_ text: String) -> String {
        var result = text
        for pattern in [
            "\(escape)\\][^\u{0007}\u{001B}]*(\u{0007}|\(escape)\\\\)",  // OSC
            "\(escape)P[\\s\\S]*?\(escape)\\\\",                          // DCS
            "\(escape)\\[[0-9;?<>=]*[ -/]*[@-~]",                       // CSI
            "\(escape)[()][0-9A-B]",                                    // charset
            "\(escape)[=>NOM78]"                                        // single-char
        ] {
            result = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: .regularExpression
            )
        }
        return result
    }

    /// ANSI-stripped and whitespace-free, the form every pattern matches on.
    static func compacted(_ rawText: String) -> String {
        stripANSI(rawText).replacingOccurrences(
            of: #"\s+"#,
            with: "",
            options: .regularExpression
        )
    }

    /// True once the weekly meter has painted, i.e. the screen is complete
    /// enough to parse. The probe stops reading at this point.
    static func hasSubscriptionScreen(_ compacted: String) -> Bool {
        firstMatch(pattern: #"weekly\d+(?:\.\d+)?%used"#, in: compacted) != nil
    }

    static func parse(
        rawText: String,
        now: Date,
        calendar: Calendar = .current
    ) -> MuseCliSubscriptionReading? {
        parse(compacted: compacted(rawText), now: now, calendar: calendar)
    }

    static func parse(
        compacted text: String,
        now: Date,
        calendar: Calendar = .current
    ) -> MuseCliSubscriptionReading? {
        guard !text.isEmpty else { return nil }

        let currentPercent = capture(
            pattern: #"current(\d+(?:\.\d+)?)%used"#,
            group: 1,
            in: text
        ).flatMap(Double.init)
        let weeklyPercent = capture(
            pattern: #"weekly(\d+(?:\.\d+)?)%used"#,
            group: 1,
            in: text
        ).flatMap(Double.init)

        guard currentPercent != nil || weeklyPercent != nil else { return nil }

        // "Current 14% used · Resets at 9:18 PM" — a clock time only, so the
        // reset is the next occurrence of that time.
        let currentReset = capture(
            pattern: #"current\d+(?:\.\d+)?%used[·•]?resetsat(\d{1,2}:\d{2})(am|pm)?"#,
            group: 1,
            in: text
        ).flatMap { clock in
            nextOccurrence(
                clock: clock,
                meridiem: capture(
                    pattern: #"current\d+(?:\.\d+)?%used[·•]?resetsat\d{1,2}:\d{2}(am|pm)"#,
                    group: 1,
                    in: text
                ),
                now: now,
                calendar: calendar
            )
        }

        // "Weekly 30% used · Resets Sep 7 at 1:00 AM" — month/day plus a time.
        let weeklyReset = weeklyResetDate(in: text, now: now, calendar: calendar)

        let reading = MuseCliSubscriptionReading(
            planName: planName(in: text),
            currentUsedPercent: clampedPercent(currentPercent),
            currentResetAt: currentReset,
            weeklyUsedPercent: clampedPercent(weeklyPercent),
            weeklyResetAt: weeklyReset
        )
        return reading.isEmpty ? nil : reading
    }

    private static func clampedPercent(_ value: Double?) -> Double? {
        guard let value, (0...100).contains(value) else { return nil }
        return value
    }

    /// `Subscription·MuseCodeHighUsageCurrent14%used` → "Muse Code High Usage".
    /// Whitespace is already gone, so the CamelCase run is re-spaced.
    private static func planName(in text: String) -> String? {
        // Bounded gap: an unbounded lazy group could bridge the label of one
        // painted frame to the meters of the next.
        guard let raw = capture(
            pattern: #"subscription[·•]?(.{1,48}?)current\d+(?:\.\d+)?%used"#,
            group: 1,
            in: text
        ), !raw.isEmpty else {
            return nil
        }
        let spaced = raw.replacingOccurrences(
            of: #"(?<=[a-z0-9])(?=[A-Z])"#,
            with: " ",
            options: .regularExpression
        )
        let trimmed = spaced.trimmingCharacters(in: CharacterSet(charactersIn: " ·•-"))
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func weeklyResetDate(
        in text: String,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        let block = #"weekly\d+(?:\.\d+)?%used[·•]?resets"#
        guard let month = capture(pattern: block + #"([a-z]{3})[a-z]*\d{1,2}"#, group: 1, in: text),
              let monthNumber = monthNumber(month),
              let day = capture(pattern: block + #"[a-z]{3}[a-z]*(\d{1,2})"#, group: 1, in: text)
                  .flatMap(Int.init) else {
            // No date component: fall back to the next occurrence of the time.
            guard let clock = capture(pattern: block + #"at(\d{1,2}:\d{2})"#, group: 1, in: text) else {
                return nil
            }
            return nextOccurrence(
                clock: clock,
                meridiem: capture(pattern: block + #"at\d{1,2}:\d{2}(am|pm)"#, group: 1, in: text),
                now: now,
                calendar: calendar
            )
        }

        let clock = capture(pattern: block + #"[a-z]{3}[a-z]*\d{1,2}at(\d{1,2}:\d{2})"#, group: 1, in: text)
        let meridiem = capture(
            pattern: block + #"[a-z]{3}[a-z]*\d{1,2}at\d{1,2}:\d{2}(am|pm)"#,
            group: 1,
            in: text
        )
        let time = clockComponents(clock, meridiem: meridiem)

        var components = DateComponents()
        components.month = monthNumber
        components.day = day
        components.hour = time.hour
        components.minute = time.minute
        components.second = 0

        // The CLI prints no year: choose the nearest candidate that has not
        // already passed by more than a day, so a December→January weekly
        // reset rolls forward correctly.
        let nowYear = calendar.component(.year, from: now)
        let tolerance = now.addingTimeInterval(-24 * 60 * 60)
        for candidateYear in [nowYear - 1, nowYear, nowYear + 1] {
            components.year = candidateYear
            if let candidate = calendar.date(from: components), candidate >= tolerance {
                return candidate
            }
        }
        return nil
    }

    /// The next time the clock reads `clock` — today if still ahead, else tomorrow.
    private static func nextOccurrence(
        clock: String,
        meridiem: String?,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        let time = clockComponents(clock, meridiem: meridiem)
        guard let today = calendar.date(
            bySettingHour: time.hour,
            minute: time.minute,
            second: 0,
            of: now
        ) else {
            return nil
        }
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today)
    }

    private static func clockComponents(
        _ clock: String?,
        meridiem: String?
    ) -> (hour: Int, minute: Int) {
        let parts = (clock ?? "").split(separator: ":")
        var hour = parts.first.flatMap { Int($0) } ?? 0
        let minute = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        switch meridiem?.lowercased() {
        case "pm": hour = hour == 12 ? 12 : hour + 12
        case "am": hour = hour == 12 ? 0 : hour
        default: break
        }
        return (min(max(hour, 0), 23), min(max(minute, 0), 59))
    }

    private static func monthNumber(_ name: String) -> Int? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: name.lowercased()) else { return nil }
        return index + 1
    }

    /// Returns the capture from the **last** match, not the first.
    ///
    /// The probe accumulates every frame the TUI paints, so the buffer holds a
    /// history of renders. The final match is the most recently painted — and
    /// taking the first would both report stale percentages and let a lazy
    /// group span two frames.
    private static func capture(pattern: String, group: Int, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        guard let match = matches.last,
              match.numberOfRanges > group,
              let captured = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[captured])
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        capture(pattern: pattern, group: 0, in: text)
    }
}

#if os(macOS)
/// Drives the Muse TUI under a pty and reads its `/usage` screen, mirroring
/// the Grok CLI probe. `--no-session-log` keeps the probe from writing session
/// records, so polling leaves the user's Muse session history untouched.
enum MuseCliUsageProbe {
    /// Measured cold-start to a parsed reading is ~6s; the deadline leaves
    /// headroom for a slow network without stalling a dashboard refresh.
    static let deadlineSeconds: TimeInterval = 20

    static func probe(binaryURL: URL, now: Date = Date()) -> MuseCliSubscriptionReading? {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var terminalSize = winsize(ws_row: 45, ws_col: 130, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &terminalSize) == 0 else {
            print("[MuseCliUsage] openpty failed")
            return nil
        }
        defer {
            if masterFD >= 0 { close(masterFD) }
        }

        let fileManager = FileManager.default
        let workingURL = fileManager.temporaryDirectory
            .appendingPathComponent("limit-counter-muse-\(UUID().uuidString)", isDirectory: true)
        try? fileManager.createDirectory(at: workingURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workingURL) }

        let process = Process()
        process.executableURL = binaryURL
        // An empty scratch workspace keeps the probe hermetic: there are no
        // project-local skills, rules or hooks to load, and `--trust-workspace`
        // (this run only, never saved) stops the CLI blocking on its trust
        // prompt. `--no-session-log` keeps it out of the session history.
        process.arguments = ["--no-session-log", "--trust-workspace"]
        process.currentDirectoryURL = workingURL
        var environment = ProcessInfo.processInfo.environment
        // The CLI resolves its config/data roots and keychain from HOME; the
        // app's own HOME is its sandbox container, which holds neither.
        if let realHome = realHomeDirectoryPath() {
            environment["HOME"] = realHome
        }
        environment["MUSE_NO_AUTO_UPDATE"] = "1"
        environment["TERM"] = "xterm-256color"
        environment["NO_COLOR"] = "1"
        process.environment = environment

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle

        do {
            try process.run()
            slaveHandle.closeFile()
        } catch {
            print("[MuseCliUsage] Failed to launch muse CLI: \(error.localizedDescription)")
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
        var queryState = MuseTerminalQueryState()
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(deadlineSeconds)
        var typedCommand = false
        var typedAt: Date?
        var submittedAt: Date?
        var sentSecondReturn = false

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
            respondToMuseTerminalQueries(in: rawText, masterFD: masterFD, state: &queryState)

            let compacted = MuseCliUsageParser.compacted(rawText)
            if MuseCliUsageParser.hasSubscriptionScreen(compacted),
               let reading = MuseCliUsageParser.parse(compacted: compacted, now: now) {
                return reading
            }

            // Never answer a trust prompt on the user's behalf: if one appears
            // the scratch workspace was not accepted, and blindly sending keys
            // would be answering a security question for them.
            if compacted.range(of: "doyoutrustthisworkspace", options: .caseInsensitive) != nil {
                print("[MuseCliUsage] The CLI asked for workspace trust; leaving that decision to the user")
                return nil
            }

            let elapsed = Date().timeIntervalSince(startedAt)
            if !typedCommand, elapsed >= 4.0 {
                // Typed as keystrokes: the TUI's editor drops a pasted burst
                // while it is still hydrating.
                for character in "/usage" {
                    writeMusePTYString(String(character), to: masterFD)
                    usleep(100_000)
                }
                typedCommand = true
                typedAt = Date()
            } else if let typedAt, submittedAt == nil,
                      Date().timeIntervalSince(typedAt) >= 1.0 {
                // The slash-command menu needs a beat to settle before it will
                // accept the return that runs the command.
                writeMusePTYString("\r", to: masterFD)
                submittedAt = Date()
            } else if let submittedAt,
                      !sentSecondReturn,
                      Date().timeIntervalSince(submittedAt) >= 2.0 {
                // Second return runs the command when the first only dismissed
                // the menu.
                writeMusePTYString("\r", to: masterFD)
                sentSecondReturn = true
            }

            usleep(100_000)
        }

        print("[MuseCliUsage] Timed out before the subscription screen rendered")
        return nil
    }

    private static func realHomeDirectoryPath() -> String? {
        let homePath = NSHomeDirectory()
        guard let range = homePath.range(of: "/Library/Containers/") else {
            return homePath
        }
        return String(homePath[..<range.lowerBound])
    }
}

private struct MuseTerminalQueryState {
    var answeredCursorPosition = false
    var answeredPrimaryAttributes = false
    var answeredSecondaryAttributes = false
    var answeredXtermVersion = false
    var answeredKittyKeyboard = false
    var answeredBackgroundColor = false
}

/// The TUI blocks its first paint until these capability queries are answered.
private func respondToMuseTerminalQueries(
    in rawText: String,
    masterFD: Int32,
    state: inout MuseTerminalQueryState
) {
    if !state.answeredCursorPosition, rawText.contains("\u{001B}[6n") {
        writeMusePTYString("\u{001B}[45;130R", to: masterFD)
        state.answeredCursorPosition = true
    }
    if !state.answeredXtermVersion,
       rawText.contains("\u{001B}[>q") || rawText.contains("\u{001B}[>0q") {
        writeMusePTYString("\u{001B}P>|LimitCounter 1.0\u{001B}\\", to: masterFD)
        state.answeredXtermVersion = true
    }
    if !state.answeredSecondaryAttributes, rawText.contains("\u{001B}[>c") {
        writeMusePTYString("\u{001B}[>41;351;0c", to: masterFD)
        state.answeredSecondaryAttributes = true
    }
    if !state.answeredPrimaryAttributes, rawText.contains("\u{001B}[c") {
        writeMusePTYString("\u{001B}[?62;1;2;6;9;15;22c", to: masterFD)
        state.answeredPrimaryAttributes = true
    }
    if !state.answeredKittyKeyboard, rawText.contains("\u{001B}[?u") {
        writeMusePTYString("\u{001B}[?0u", to: masterFD)
        state.answeredKittyKeyboard = true
    }
    if !state.answeredBackgroundColor, rawText.contains("\u{001B}]11;?") {
        writeMusePTYString("\u{001B}]11;rgb:1e1e/1e1e/1e1e\u{001B}\\", to: masterFD)
        state.answeredBackgroundColor = true
    }
}

private func writeMusePTYString(_ string: String, to fd: Int32) {
    let bytes = Array(string.utf8)
    bytes.withUnsafeBufferPointer { pointer in
        guard let baseAddress = pointer.baseAddress else { return }
        _ = write(fd, baseAddress, pointer.count)
    }
}
#endif

/// Locates the `muse` launcher. A user-granted bookmark wins; otherwise the
/// standard install path is tried, which works when the app is not sandboxed.
enum MuseCliBinaryLocator {
    static let defaultRelativePath = ".local/bin/muse"

    static func resolve(fields: [String: String]) -> (url: URL, stop: () -> Void)? {
        #if os(macOS)
        if let bookmarkBase64 = fields[SpendProviderCredentialField.museCliBookmark],
           let bookmarkData = Data(base64Encoded: bookmarkBase64) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    print("[MuseCliUsage] Muse CLI bookmark is stale; re-grant it in Settings")
                }
                let didStart = url.startAccessingSecurityScopedResource()
                if let binary = binaryURL(within: url) {
                    return (binary, { if didStart { url.stopAccessingSecurityScopedResource() } })
                }
                if didStart { url.stopAccessingSecurityScopedResource() }
            }
        }

        // Fall back to the standard install path when it is genuinely
        // runnable, the same way the Grok CLI probe resolves `~/.grok`. The
        // explicit grant above stays the preferred route and is how to point
        // the app at a launcher installed elsewhere.
        let fallback = defaultBinaryURL()
        if FileManager.default.fileExists(atPath: fallback.path) {
            return (fallback, {})
        }
        #endif
        return nil
    }

    /// Accepts either the launcher itself or a folder that contains it.
    ///
    /// Existence, not `isExecutableFile`: the sandbox denies the execute-bit
    /// check (`access(X_OK)`) even for a folder the user just granted through
    /// the open panel, so testing executability here rejects a launcher that
    /// is plainly present. Whether it actually runs is settled by launching
    /// it, which reports a real error.
    static func binaryURL(within url: URL) -> URL? {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        if !isDirectory.boolValue {
            return url
        }
        for candidate in ["muse", "bin/muse", ".local/bin/muse"] {
            let candidateURL = url.appendingPathComponent(candidate)
            var candidateIsDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidateURL.path, isDirectory: &candidateIsDirectory),
               !candidateIsDirectory.boolValue {
                return candidateURL
            }
        }
        return nil
    }

    static func defaultBinaryURL() -> URL {
        let homePath = NSHomeDirectory()
        let realHome: String
        if let range = homePath.range(of: "/Library/Containers/") {
            realHome = String(homePath[..<range.lowerBound])
        } else {
            realHome = homePath
        }
        return URL(fileURLWithPath: realHome, isDirectory: true)
            .appendingPathComponent(defaultRelativePath)
    }
}

/// The CLI carries no anti-abuse risk, so it refreshes on a normal dashboard
/// cadence rather than the console scrape's hourly cap. The probe still costs
/// a few seconds of process time, so successive refreshes reuse the cache.
enum MuseCliRefreshCadence {
    static let successfulFetchInterval: TimeInterval = 10 * 60
    static let failedFetchRetryInterval: TimeInterval = 30 * 60

    static func isDue(
        now: Date,
        lastSuccessfulFetchAt: Date?,
        lastAttemptAt: Date?,
        userInitiated: Bool = false
    ) -> Bool {
        // A manual refresh always re-probes: the user is asking for now.
        if userInitiated { return true }
        guard let lastAttemptAt else { return true }

        if let lastSuccessfulFetchAt, lastSuccessfulFetchAt >= lastAttemptAt {
            return now.timeIntervalSince(lastSuccessfulFetchAt) >= successfulFetchInterval
        }
        return now.timeIntervalSince(lastAttemptAt) >= failedFetchRetryInterval
    }
}

actor MuseCliRefreshCache {
    enum FetchDecision {
        case fetch
        case cached(MuseCliSubscriptionReading?)
    }

    private struct PersistedState: Codable {
        var reading: MuseCliSubscriptionReading?
        var lastSuccessfulFetchAt: Date?
        var lastAttemptAt: Date?
    }

    static let shared = MuseCliRefreshCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "meta.museCliRefreshCache.v1"

    private let defaults: UserDefaults
    private let persistenceKey: String
    private var state: PersistedState?

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = MuseCliRefreshCache.defaultPersistenceKey
    ) {
        self.defaults = defaults
            ?? UserDefaults(suiteName: Self.appGroupID)
            ?? .standard
        self.persistenceKey = persistenceKey
        state = self.defaults.data(forKey: persistenceKey).flatMap {
            try? JSONDecoder().decode(PersistedState.self, from: $0)
        }
    }

    func decision(now: Date, userInitiated: Bool) -> FetchDecision {
        guard let state else { return .fetch }
        guard !MuseCliRefreshCadence.isDue(
            now: now,
            lastSuccessfulFetchAt: state.lastSuccessfulFetchAt,
            lastAttemptAt: state.lastAttemptAt,
            userInitiated: userInitiated
        ) else {
            return .fetch
        }
        return .cached(state.reading)
    }

    @discardableResult
    func recordResult(_ reading: MuseCliSubscriptionReading?, now: Date) -> MuseCliSubscriptionReading? {
        var next = state ?? PersistedState(reading: nil, lastSuccessfulFetchAt: nil, lastAttemptAt: nil)
        next.lastAttemptAt = now
        if let reading {
            next.reading = reading
            next.lastSuccessfulFetchAt = now
        }
        state = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: persistenceKey)
        }
        return reading ?? next.reading
    }
}

