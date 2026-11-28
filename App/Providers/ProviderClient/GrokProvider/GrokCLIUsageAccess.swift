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
