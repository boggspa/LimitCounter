import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Unified Credential Import Service

/// Unified credential import service for all providers.
/// Supports auto-detection of known credential files and manual file import.
// MARK: - CredentialImportService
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

    struct DevinAuthState {
        let apiKey: String?
        let accountIdentifier: String?
        let extraFields: [String: String]?
    }

    // MARK: - Provider-Specific Parsers

}
