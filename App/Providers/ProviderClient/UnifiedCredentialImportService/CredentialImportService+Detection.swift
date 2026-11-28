import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CredentialImportService (extension)

extension CredentialImportService {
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
}
