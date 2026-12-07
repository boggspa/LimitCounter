import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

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
                case .devin:
                    return "Select state.vscdb so Limit Counter can read the daily and weekly quota the Devin app caches."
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

