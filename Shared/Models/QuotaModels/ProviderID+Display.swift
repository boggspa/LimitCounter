import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - ProviderID

#if os(macOS)
public extension ProviderID {
    var appIconImage: NSImage? {
        for candidate in appIconCandidates {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate.bundleIdentifier) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
        }

        let fileManager = FileManager.default
        let searchRoots: [URL] = [
            URL(fileURLWithPath: "/Applications"),
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]

        for root in searchRoots {
            for candidate in appIconCandidates {
                for appName in candidate.applicationNames {
                    let appURL = root.appendingPathComponent(appName)
                    if fileManager.fileExists(atPath: appURL.path) {
                        return NSWorkspace.shared.icon(forFile: appURL.path)
                    }
                }
            }
        }

        return nil
    }

    private var appIconCandidates: [AppIconCandidate] {
        switch self {
        case .claude:
            return [
                AppIconCandidate(bundleIdentifier: "com.anthropic.Claude", applicationNames: ["Claude.app", "Claude Code.app"]),
                AppIconCandidate(bundleIdentifier: "com.anthropic.claude", applicationNames: ["Claude.app", "Claude Code.app"])
            ]
        case .openai:
            return [
                AppIconCandidate(bundleIdentifier: "com.openai.codex", applicationNames: ["Codex.app"]),
                AppIconCandidate(bundleIdentifier: "com.openai.chat", applicationNames: ["ChatGPT.app"])
            ]
        case .openaiAPI:
            return [
                AppIconCandidate(bundleIdentifier: "com.openai.chat", applicationNames: ["ChatGPT.app"])
            ]
        case .chatgpt:
            return [
                AppIconCandidate(bundleIdentifier: "com.openai.chat", applicationNames: ["ChatGPT.app"])
            ]
        case .devin:
            return [
                AppIconCandidate(bundleIdentifier: "com.cognition.devin", applicationNames: ["Devin.app"]),
                AppIconCandidate(bundleIdentifier: "com.cognition.devin", applicationNames: ["Devin.app"])
            ]
        case .cursor:
            return [
                AppIconCandidate(bundleIdentifier: "com.cursor.Cursor", applicationNames: ["Cursor.app"]),
                AppIconCandidate(bundleIdentifier: "com.anysphere.cursor", applicationNames: ["Cursor.app"])
            ]
        case .kimi:
            // Kimi 3.x ships a textured app icon whose fine detail aliases into
            // a corrupted-looking block at dashboard sizes. Use the bundled,
            // small-size official mark instead.
            return []
        case .grok:
            return [
                AppIconCandidate(bundleIdentifier: "ai.x.grok", applicationNames: ["Grok.app"]),
                AppIconCandidate(bundleIdentifier: "com.x.grok", applicationNames: ["Grok.app"])
            ]
        case .antigravity:
            // The installed Antigravity app icon aliases into an unreadable
            // raster tile at dashboard size. Use the bundled official mark.
            return []
        case .ollama:
            return [
                AppIconCandidate(bundleIdentifier: "com.electron.ollama", applicationNames: ["Ollama.app"]),
                AppIconCandidate(bundleIdentifier: "ai.ollama.ollama", applicationNames: ["Ollama.app"])
            ]
        case .x, .gemini, .mistral, .deepseek, .cerebras, .meta, .codexTelemetry, .openrouter, .qwen, .mimo, .minimax, .heatmap:
            return []
        }
    }
}


#endif

// MARK: - ProviderID

#if canImport(UIKit)
public extension ProviderID {
    var bundledLogoImage: UIImage? {
        let assetName = bundledLogoAssetName
        guard !assetName.isEmpty else { return nil }
        return UIImage(named: assetName)
    }
}

#endif

