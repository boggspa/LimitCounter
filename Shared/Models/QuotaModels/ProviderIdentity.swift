import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Provider Identity

public enum ProviderID: String, Codable, CaseIterable, Identifiable, Hashable {
    case claude
    case openai
    case openaiAPI
    case chatgpt
    case codexTelemetry
    case devin
    case cursor
    case x
    case gemini
    case kimi
    case grok
    case antigravity
    case mistral
    case deepseek
    case cerebras
    case meta
    case ollama
    case openrouter
    case qwen
    case mimo
    case minimax
    case heatmap

    public static var userFacingCases: [ProviderID] {
        allCases.filter { $0.isUserFacingInProviderLists }
    }

    public var id: String { rawValue }

    public nonisolated var isUserFacingInProviderLists: Bool {
        self != .codexTelemetry && self != .heatmap
    }

    /// Every dashboard surface the user can drag to reorder.
    ///
    /// Deliberately wider than `isUserFacingInProviderLists`: the
    /// activity heatmap is not a provider in the settings/visibility
    /// lists, but it *is* a dashboard card that takes part in the
    /// drag-to-reorder order. Codex telemetry never renders its own
    /// card (it folds into the Codex card), so it stays out.
    public nonisolated var isOrderableDashboardCard: Bool {
        self != .codexTelemetry
    }

    public var displayName: String {
        switch self {
        case .claude:   return "Claude"
        case .openai:   return "Codex"
        case .openaiAPI:
            return "OpenAI API"
        case .chatgpt:  return "ChatGPT"
        case .codexTelemetry:
            return "Codex Telemetry"
        case .devin: return "Devin"
        case .cursor:   return "Cursor"
        case .x:        return "X"
        case .gemini:   return "Gemini"
        case .kimi:     return "Kimi Code"
        case .grok:     return "Grok"
        case .antigravity:
            return "Antigravity"
        case .mistral:  return "Mistral"
        case .deepseek: return "DeepSeek"
        case .cerebras: return "Cerebras"
        case .meta:     return "Meta API"
        case .ollama:   return "Ollama"
        case .openrouter: return "OpenRouter"
        case .qwen:     return "Qwen Token Plan"
        case .mimo:     return "MiMo Token Plan"
        case .minimax:  return "MiniMax"
        case .heatmap:  return "Activity Heatmap"
        }
    }

    public var snapshotDisplayName: String {
        switch self {
        case .openai:
            return "Codex"
        case .openaiAPI:
            return "OpenAI API"
        case .chatgpt:
            return "ChatGPT"
        case .codexTelemetry:
            return "Codex Telemetry"
        case .claude, .devin, .cursor, .x, .gemini, .kimi, .grok,
                .antigravity, .mistral, .deepseek, .cerebras, .meta, .ollama, .openrouter, .qwen, .mimo, .minimax, .heatmap:
            return displayName
        }
    }

    public var iconName: String {
        switch self {
        case .claude:   return "brain.head.profile.fill"
        case .openai:   return "terminal.fill"
        case .openaiAPI:
            return "chart.line.uptrend.xyaxis"
        case .chatgpt:  return "bubble.left.and.bubble.right.fill"
        case .codexTelemetry:
            return "cpu.fill"
        case .devin: return "wave.3.right"
        case .cursor:   return "cursorarrow.rays"
        case .x:        return "xmark"
        case .gemini:   return "sparkles"
        case .kimi:     return "moon.stars.fill"
        case .grok:     return "bolt.fill"
        case .antigravity:
            return "a.circle.fill"
        case .mistral:  return "m.square.fill"
        case .deepseek: return "d.circle.fill"
        case .cerebras: return "c.circle.fill"
        case .meta:     return "infinity"
        case .ollama:   return "circle.grid.2x2.fill"
        case .openrouter: return "arrow.left.arrow.right.circle.fill"
        case .qwen:     return "q.circle.fill"
        case .mimo:     return "m.circle.fill"
        case .minimax:  return "waveform"
        case .heatmap:  return "calendar.badge.clock"
        }
    }

    /// TaskWraith's model-catalogue brand accent (`--provider-<class>-color` in its theme.css),
    /// so every provider surface matches the model usage page. The meter severity gradient
    /// (orange ≥60%, red ≥90%) comes from usageColor(), independently of this accent.
    /// ModelUsageSourceTests keeps these in step with `TaskWraithBranding`.
    public var accentColorHex: String {
        switch self {
        case .claude:   return "#B16105"
        case .openai, .openaiAPI, .chatgpt, .codexTelemetry:
            return "#705AFF" // codex: TaskWraith gives OpenAI models the Codex seat's accent
        case .devin:    return "#4878AE"
        case .cursor:   return "#8C7508"
        case .x:        return "#757575"
        case .gemini:   return "#346EEC"
        case .kimi:     return "#0073E6"
        case .grok:     return "#757575"
        case .antigravity:
            return "#308713"
        case .mistral:  return "#D44404"
        case .deepseek: return "#4E6AEE"
        case .cerebras: return "#BB584A"
        case .meta:     return "#1671EA"
        case .ollama:   return "#976C52"
        case .openrouter: return "#E02948"
        case .qwen:     return "#8C52EF" // alibaba
        case .mimo:     return "#008844" // xiaomi
        case .minimax:  return "#C044A4"
        case .heatmap:  return "#8E8E93" // TaskWraith brands no heatmap: neutral, not a borrowed blue
        }
    }

    public var bundledLogoAssetName: String {
        switch self {
        case .claude:
            return "ProviderClaudeLogo"
        case .openai:
            return "ProviderCodexLogo"
        case .openaiAPI:
            return "ProviderChatGPTLogo"
        case .chatgpt:
            return "ProviderChatGPTLogo"
        case .codexTelemetry:
            return "ProviderCodexLogo"
        case .devin:
            return "ProviderDevinLogo"
        case .cursor:
            return "ProviderCursorLogo"
        case .x:
            return "ProviderXLogo"
        case .gemini:
            return "ProviderGeminiLogo"
        case .kimi:
            return "ProviderKimiLogo"
        case .grok:
            return "ProviderGrokLogo"
        case .antigravity:
            return "ProviderAntigravityLogo"
        case .mistral:
            return "ProviderMistralLogo"
        case .deepseek:
            return "ProviderDeepSeekLogo"
        case .cerebras:
            return "ProviderCerebrasLogo"
        case .meta:
            return "ProviderMetaLogo"
        case .ollama:
            return "ProviderOllamaLogo"
        case .openrouter:
            return "ProviderOpenRouterLogo"
        case .qwen:
            return "ProviderQwenLogo"
        case .mimo:
            return "ProviderMiMoLogo"
        case .minimax:
            return "ProviderMiniMaxLogo" // Waveform mark from MiniMax's official logo (github.com/MiniMax-AI)
        case .heatmap:
            return ""
        }
    }

    public var integrationStatus: ProviderIntegrationStatus {
        switch self {
        case .chatgpt, .codexTelemetry:
            return .prototype
        case .claude, .openai, .openaiAPI, .devin, .cursor, .x, .gemini, .kimi,
                .grok, .antigravity, .mistral, .deepseek, .cerebras, .meta, .ollama, .openrouter, .qwen, .mimo, .minimax:
            return .session
        case .heatmap:
            return .session
        }
    }

    public var configurationTitle: String {
        switch self {
        case .x:
            return "The X Subscription"
        case .claude:
            return "Claude Code local session"
        case .openai:
            return "Codex ChatGPT session"
        case .openaiAPI:
            return "OpenAI organization usage API"
        case .chatgpt:
            return "ChatGPT local desktop cache"
        case .codexTelemetry:
            return "Codex local telemetry folder"
        case .devin:
            return "Devin local quota cache"
        case .cursor:
            return "Cursor web session and local state"
        case .gemini:
            return "Gemini CLI local session"
        case .kimi:
            return "Kimi Code API or CLI session"
        case .grok:
            return "Grok CLI weekly quota"
        case .antigravity:
            return "Antigravity CLI quota"
        case .mistral:
            return "Mistral Vibe usage and allowance"
        case .deepseek:
            return "DeepSeek API credit balance and top-ups"
        case .cerebras:
            return "Cerebras usage import"
        case .meta:
            return "Meta API credits, Muse spend and subscription"
        case .ollama:
            return "Ollama Cloud session"
        case .openrouter:
            return "OpenRouter API usage tracking"
        case .qwen:
            return "Qwen Model Studio token plan"
        case .mimo:
            return "Xiaomi MiMo Token Plan"
        case .minimax:
            return "MiniMax Token Plan usage and credits"
        case .heatmap:
            return "Activity Heatmap"
        }
    }

    public var configurationDescription: String {
        switch self {
        case .x:
            return "Reads the shared weekly allowance for Cursor, Grok and Grok Bot on The X Subscription using the connected Cursor account. Legacy Cursor and Grok plans keep their own provider entries."
        case .claude:
            return "Reads local Claude Code transcripts under `~/.claude` for token stats. Uses a pasted OAuth token or Limit Counter's mirrored OAuth token for live 5-hour and 7-day quota meters. An optional Anthropic Admin API key adds the Console organisation's month-to-date API spend under Usage Credits."
        case .openai:
            return "Uses a ChatGPT-authorized Codex session to read the private 5-hour and 7-day usage surface. An optional `~/.codex` folder grant follows CLI token rotation without repeated prompts. An optional OpenAI admin API key adds the organisation's month-to-date API costs under Usage Credits."
        case .openaiAPI:
            return "Uses an OpenAI admin API key and project ID to read official 30-day usage, request, and cost history from OpenAI organization APIs."
        case .chatgpt:
            return "Reads the local ChatGPT macOS app cache and turns recent conversation activity into local usage-style snapshots."
        case .codexTelemetry:
            return "Reads the local Codex store you point it at and turns event counts and token totals into snapshots."
        case .devin:
            return "Reads the local Devin quota cache or a user-provided export and normalizes the quota windows."
        case .cursor:
            return "Uses a Cursor web session or dashboard token for live usage, and can read local Cursor state for cached account metadata."
        case .gemini:
            return "Reads local Gemini CLI history and metadata from `~/.gemini` and turns it into usage snapshots."
        case .kimi:
            return "Uses a Kimi Code Console API key or imported CLI OAuth folder for 5-hour and weekly quota. An optional kimi.ai web session adds the shared monthly membership-credit meter and supplies the 5-hour meter when it answers."
        case .grok:
            return "Reads the Grok CLI quota and activity from a user-granted `~/.grok` folder. Keep legacy Grok plans here; use X for the unified allowance shared with Cursor and Grok Bot."
        case .antigravity:
            return "Reads an explicitly granted Antigravity CLI session and requests the official 5-hour and 7-day quota summary on a looping cadence (4m → 7m → 16m → 3m → 21m), or immediately on manual refresh."
        case .mistral:
            return "Estimates Vibe spend under `~/.vibe` TaskWraith-style (unique payload chars÷4 × catalogue rates). The Vibe Code budget can be entered manually, or supplied by an Enterprise Admin API key."
        case .deepseek:
            return "Uses the official DeepSeek balance API for current credits. An optional cumulative top-up total derives a credit-used meter, while observed balance decreases remain a separate monthly estimate."
        case .cerebras:
            return "Imports an official Cerebras Analytics CSV or a manual balance anchor. Optional local telemetry is displayed as an API-price estimate."
        case .meta:
            return "Projects Muse session spend from a granted `~/.local/share/muse` folder using catalog rates (TaskWraith-compatible). Grant the local Muse CLI for live Muse Code subscription meters (Current usage and Weekly limit, refreshed every 10 minutes); an imported dev.meta.ai session is the fallback and also anchors billing-period spend. Preload/remaining still derive credit used. Soft monthly budget defaults to $15 and resets on the 1st."
        case .ollama:
            return "Uses your Ollama session cookie (`__Secure-session`) to read Session usage and Weekly usage meters, or the monthly included-usage dollar budget ($X of $Y), from ollama.com/settings."
        case .openrouter:
            return "Uses an OpenRouter API key to read spend and any key spending cap from the official `https://openrouter.ai/api/v1/auth/key` endpoint. The credit meter uses the total credit you enter, or reads `/api/v1/credits` exactly when you add a management key."
        case .qwen:
            return "Uses an imported Alibaba Cloud Model Studio web session to read the personal token plan quota meter (monthly on current Standard plans, 7-day on older ones), plan metadata, and reset date. A manual percent anchor is used when no session is imported."
        case .mimo:
            return "Uses an imported Xiaomi MiMo console web session to read the plan quota meter and renewal metadata from platform.xiaomimimo.com."
        case .minimax:
            return "Uses your MiniMax Subscription Key to read the shared 5-hour and weekly Token Plan quota and reset times. An optional API key reads your available account credits alongside those meters."
        case .heatmap:
            return "Aggregated usage activity across all enabled services."
        }
    }

    public var primaryCredentialLabel: String {
        switch self {
        case .x:
            return "Cursor dashboard session for The X Subscription"
        case .claude:
            return "Claude Code data root"
        case .openai:
            return "Codex session access token"
        case .openaiAPI:
            return "OpenAI admin API key"
        case .chatgpt:
            return "ChatGPT app data folder"
        case .codexTelemetry:
            return "Codex telemetry folder"
        case .devin:
            return "Devin access token"
        case .cursor:
            return "Cursor web session cookie or dashboard token"
        case .gemini:
            return "Gemini CLI data root"
        case .kimi:
            return "Kimi Code API key"
        case .grok:
            return "Grok CLI data folder"
        case .antigravity:
            return "Antigravity CLI data folder"
        case .mistral:
            return "Mistral Admin API key (optional)"
        case .deepseek:
            return "DeepSeek API key"
        case .cerebras:
            return "Cerebras Analytics CSV or data folder"
        case .meta:
            return "Muse data folder"
        case .ollama:
            return "Session Cookie (__Secure-session)"
        case .openrouter:
            return "OpenRouter API key"
        case .qwen:
            return "Qwen Model Studio web session"
        case .mimo:
            return "Xiaomi MiMo web session"
        case .minimax:
            return "MiniMax Subscription Key (sk-cp)"
        case .heatmap:
            return ""
         }
     }

    public var secondaryCredentialLabel: String? {
        switch self {
        case .claude:
            return "OAuth token (optional)"
        case .chatgpt, .x, .gemini, .kimi, .grok, .antigravity, .deepseek,
              .codexTelemetry, .meta, .ollama, .openrouter, .qwen, .mimo, .minimax, .heatmap:
            return nil
        case .mistral:
            return "Vibe Code budget (optional)"
        case .cerebras:
            return "Purchased credits (optional)"
        case .openaiAPI:
            return "Project ID"
        case .openai:
            return "ChatGPT account ID"
        case .devin:
            return "Team ID (optional)"
        case .cursor:
            return "Team slug or org ID"
        }
    }

    public var securityNote: String {
        switch self {
        case .x:
            return "Uses only the Cursor session or local data folder you intentionally connect to read your unified subscription usage. Credentials stay in Keychain. It does not change or combine subscriptions."
        case .openai:
            return "Use only a Codex session or `~/.codex` folder you intentionally grant from an account you control. Folder access is limited to following `auth.json` session rotation. An optional admin API key is stored in Keychain and sent only to `https://api.openai.com/v1/organization/costs`."
        case .openaiAPI:
            return "Use only an OpenAI admin key you intentionally create for usage reporting, and scope it to the organization/project you control."
        case .chatgpt:
            return "Use only the local ChatGPT desktop app data folder you intentionally select from an account you control."
        case .codexTelemetry:
            return "Use only local Codex log folders or exports you intentionally point the app at."
        case .claude:
            return "Use only Claude Code logs, OAuth tokens, or keychain access you intentionally provide. An optional Admin API key is stored in Keychain and sent only to `https://api.anthropic.com/v1/organizations/cost_report`."
        case .cursor:
            return "Use only a Cursor web credential you intentionally import. Local Cursor state is read only for cached metadata."
        case .devin:
            return "Use only credentials the user intentionally enters or exports."
        case .gemini:
            return "Use only local Gemini CLI log folders or history you intentionally point the app at."
        case .kimi:
            return "Use only a Kimi Code API key, CLI OAuth folder, or kimi.ai web session you intentionally provide. Web session tokens are stored in Keychain and used only for membership quota reporting."
        case .grok:
            return "Runs only the local Grok CLI `/usage` command against the `~/.grok` folder you grant. No prompts are sent and no xAI credentials are extracted."
        case .antigravity:
            return "Reads only the official CLI OAuth session file from the folder you grant, then requests quota summary on a 4→7→16→3→21 minute loop (or immediately on manual refresh). It does not send model prompts or read browser data."
        case .mistral:
            return "Reads Vibe `meta.json` and estimates character lengths from `messages.jsonl` (content is not stored) from a folder you grant. Admin keys and manual billing anchors are stored in Keychain."
        case .deepseek:
            return "Uses only the DeepSeek API key you enter to request the documented balance endpoint."
        case .cerebras:
            return "Reads only the Cerebras CSV or folder you explicitly select. It does not inspect browser sessions or private web APIs."
        case .meta:
            return "Reads Muse `session.jsonl` usage fields from a folder you grant. Subscription meters come from the granted local Muse CLI (run read-only with `--no-session-log`, every 10 minutes). An imported dev.meta.ai session is stored in Keychain and each console surface is read no more than hourly; manual billing anchors are also stored in Keychain. Meta has no documented balance API."
        case .ollama:
            return "Stores your Ollama `__Secure-session` cookie securely in macOS Keychain. Used only to read your usage meters from ollama.com/settings."
        case .openrouter:
            return "Uses only the OpenRouter API key you enter to request the documented usage tracking endpoint at `https://openrouter.ai/api/v1/auth/key`. An optional management key is stored in Keychain and sent only to `https://openrouter.ai/api/v1/credits`."
        case .qwen:
            return "Stores your imported Alibaba Cloud Model Studio web session securely in macOS Keychain. Used only to read your token plan quota meter from the Model Studio console."
        case .mimo:
            return "Stores your imported Xiaomi MiMo console web session securely in macOS Keychain. Used only to read your plan quota meter from platform.xiaomimimo.com."
        case .minimax:
            return "Stores your Subscription Key and optional balance API key in Keychain. Sends each only to MiniMax's official quota or account-balance API. Refreshing reads usage without sending model prompts."
        case .heatmap:
            return "Aggregates only locally available data."
          }
      }
}

#if os(macOS)
public struct AppIconCandidate {
    let bundleIdentifier: String
    let applicationNames: [String]
}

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
#elseif canImport(UIKit)
public extension ProviderID {
    var bundledLogoImage: UIImage? {
        let assetName = bundledLogoAssetName
        guard !assetName.isEmpty else { return nil }
        return UIImage(named: assetName)
    }
}
#endif

public enum ProviderIntegrationStatus: String, Codable, Hashable {
    case prototype
    case session
    case enterprise

    public var badgeTitle: String {
        switch self {
        case .prototype: return "Prototype"
        case .session:   return "Local Session"
        case .enterprise: return "Enterprise"
        }
    }
}

