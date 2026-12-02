import Foundation




/// Attribution for archive sources on every surface (dashboard, heatmap, iPhone).
/// A source that spans providers, or one this build does not know, claims none
/// rather than borrowing another provider's identity.

// MARK: - LocalModelUsageSource

nonisolated enum LocalModelUsageSource: String, CaseIterable, Codable, Sendable {
    case codex, claude, taskwraith, grok, gemini, kimi, mistral, antigravity
    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .taskwraith: return "TaskWraith"
        case .antigravity: return "Antigravity Desktop"
        case .grok: return "Grok CLI"
        case .gemini: return "Gemini CLI"
        case .kimi: return "Kimi CLI"
        case .mistral: return "Mistral Vibe"
        }
    }
}

