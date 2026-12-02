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
nonisolated extension ClaudeCodeSecurityToolReader {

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
}
