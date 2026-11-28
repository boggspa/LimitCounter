import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - ProviderID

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

}

