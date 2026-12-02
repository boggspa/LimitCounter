import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


#if os(macOS)
// MARK: - MuseCliUsageProbe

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
#endif
