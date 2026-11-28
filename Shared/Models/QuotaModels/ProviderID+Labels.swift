import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit

// MARK: - ProviderID (extension)

extension ProviderID {
    public static var userFacingCases: [ProviderID] {
        allCases.filter { $0.isUserFacingInProviderLists }
    }
    public var id: String { rawValue }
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
}

#endif
