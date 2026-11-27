import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Window

public struct QuotaWindow: Codable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let label: String
    public let windowKind: QuotaWindowKind
    public let used: Double
    public let total: Double?
    public let resetDate: Date?        // nil = rolling or unavailable
    public let unit: String            // "tokens", "requests", "USD"
    public let subtitle: String?       // optional extra context line

    public var fractionUsed: Double {
        if let resetDate, resetDate < Date() {
            return 0
        }
        guard let total, total > 0 else { return 0 }
        return min(used / total, 1.0)
    }

    public var hasExplicitLimit: Bool {
        total != nil && total! > 0
    }

    public var percentageUsed: Int {
        Int((fractionUsed * 100).rounded())
    }

    public var displayUnit: String {
        switch unit.lowercased() {
        case "tokens", "tok":
            return "tokens"
        case "requests", "req":
            return "requests"
        case "usd", "$":
            return "$"
        case "gbp", "£":
            return "£"
        case "eur", "€":
            return "€"
        default:
            return unit
        }
    }

    public var isCurrencyMetric: Bool {
        let normalized = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["$", "£", "€"].contains(normalized) { return true }
        return Locale.commonISOCurrencyCodes.contains(normalized.uppercased())
    }

    public var measurementSummary: String {
        if let resetDate, resetDate < Date() {
            if let total {
                if isCurrencyMetric {
                    return "\(formattedMetricValue(0, unit: unit)) of \(formattedMetricValue(total, unit: unit))"
                }
                return "0 / \(total.compactString) \(displayUnit)"
            }
            return formattedMetricValue(0, unit: unit)
        }

        if let total {
            if isCurrencyMetric {
                return "\(formattedMetricValue(used, unit: unit)) of \(formattedMetricValue(total, unit: unit))"
            }
            return "\(used.compactString) / \(total.compactString) \(displayUnit)"
        }
        if let subtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !subtitle.isEmpty {
            return subtitle
        }
        return formattedMetricValue(used, unit: unit)
    }

    public var leadingValueText: String {
        if let resetDate, resetDate < Date() {
            if isCurrencyMetric { return formattedMetricValue(0, unit: unit) }
            return hasExplicitLimit ? "0%" : formattedMetricValue(0, unit: unit)
        }
        if isCurrencyMetric { return formattedMetricValue(used, unit: unit) }
        return hasExplicitLimit ? "\(percentageUsed)%" : formattedMetricValue(used, unit: unit)
    }

    public func leadingValueText(for providerID: ProviderID?) -> String {
        guard providerID == .mistral, isCurrencyMetric else { return leadingValueText }
        if let resetDate, resetDate < Date() {
            return formattedMetricValue(0, unit: unit)
        }
        return formattedMetricValue(used, unit: unit, maximumFractionDigits: 4)
    }

    public nonisolated init(
        id: UUID = UUID(),
        label: String,
        windowKind: QuotaWindowKind,
        used: Double,
        total: Double? = nil,
        resetDate: Date? = nil,
        unit: String,
        subtitle: String? = nil
    ) {
        self.id = id
        self.label = label
        self.windowKind = windowKind
        self.used = used
        self.total = total
        self.resetDate = resetDate
        self.unit = unit
        self.subtitle = subtitle
    }

    public func pace(providerID: ProviderID? = nil, at date: Date = Date()) -> QuotaPace? {
        guard hasExplicitLimit, let total, total > 0 else { return nil }
        guard let resetDate, resetDate > date else { return nil }
        guard let duration = inferredPaceDuration(providerID: providerID), duration > 0 else { return nil }

        let remaining = resetDate.timeIntervalSince(date)
        let elapsed = min(max(duration - remaining, 0), duration)
        let expectedFraction = min(max(elapsed / duration, 0), 1)

        let actualFraction = min(max(used / total, 0), 1)

        let delta = actualFraction - expectedFraction
        let tolerance = 0.02
        let state: QuotaPaceState
        if delta > tolerance {
            state = .behind
        } else if delta < -tolerance {
            state = .ahead
        } else {
            state = .onTrack
        }

        return QuotaPace(
            expectedFraction: expectedFraction,
            actualFraction: actualFraction,
            deltaFraction: delta,
            state: state
        )
    }

    /// Best-effort length of this window's period, from its label, subtitle
    /// and kind. Shared by pace tracking and reset detection.
    public func inferredPeriodDuration(providerID: ProviderID? = nil) -> TimeInterval? {
        inferredPaceDuration(providerID: providerID)
    }

    private func inferredPaceDuration(providerID: ProviderID?) -> TimeInterval? {
        let descriptor = "\(label) \(subtitle ?? "")".lowercased()

        if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") {
            return 5 * 60 * 60
        }

        if descriptor.contains("24h") || descriptor.contains("24-hour") || descriptor.contains("daily") {
            return 24 * 60 * 60
        }

        if descriptor.contains("7d") || descriptor.contains("7-day") || descriptor.contains("weekly") {
            return 7 * 24 * 60 * 60
        }

        switch windowKind {
        case .session:
            // Meta's only session window is Muse Code's rolling current-usage
            // meter, which shares the five-hour shape Codex and Claude use.
            if descriptor.contains("session")
                || providerID == .openai
                || providerID == .claude
                || providerID == .meta {
                return 5 * 60 * 60
            }
            return nil
        case .daily:
            return 24 * 60 * 60
        case .weekly:
            return 7 * 24 * 60 * 60
        case .monthly:
            return 30 * 24 * 60 * 60
        case .yearly:
            return 365 * 24 * 60 * 60
        case .sliding:
            return nil
        case .project, .custom:
            return nil
        }
    }

    public func segmentCount(for providerID: ProviderID?) -> Int? {
        guard let providerID = providerID else { return nil }
        
        let descriptor = label.lowercased()
        
        switch providerID {
        case .openai, .chatgpt, .openaiAPI:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") || descriptor.contains("luna") { return 7 }
        case .claude:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") || descriptor.contains("fable") { return 7 }
        case .gemini:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") { return 7 }
        case .kimi, .minimax:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") { return 7 }
            if descriptor.contains("monthly") { return 4 }
        case .antigravity:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") { return 7 }
        case .mistral:
            if descriptor.contains("api") || descriptor.contains("vibe") { return 4 }
        case .cursor:
            if descriptor.contains("plan") || descriptor.contains("auto") || descriptor.contains("api") { return 4 }
        case .grok:
            if descriptor.contains("weekly") { return 7 }
        case .ollama:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") { return 7 }
            if descriptor.contains("free") || descriptor.contains("included") || descriptor.contains("month") { return 4 }
        case .devin:
            if descriptor.contains("daily") { return 6 }
            if descriptor.contains("weekly") { return 7 }
        case .mimo:
            if descriptor.contains("monthly") || descriptor.contains("plan") { return 4 }
        case .qwen:
            if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") || descriptor.contains("session") { return 5 }
            if descriptor.contains("weekly") || descriptor.contains("7-day") { return 7 }
            if descriptor.contains("month") { return 4 }
        case .meta:
            if descriptor.contains("weekly") { return 7 }
            if descriptor.contains("credit") || descriptor.contains("monthly") { return 4 }
        case .deepseek, .cerebras, .openrouter:
            if descriptor.contains("credit") || descriptor.contains("monthly") { return 4 }
        default:
            return nil
        }
        
        return nil
    }
}

