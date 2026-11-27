import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account
// MARK: - Per-Model Quota Tracking

struct ModelQuotaInfo {
    var modelName: String = ""
    var resetDate: Date?
    var isExhausted: Bool = false
    var errorCount: Int = 0
    var firstErrorDate: Date?
    var dailyRequests: Double = 0
    var weeklyRequests: Double = 0
    var oldestDailyRequestAt: Date?
    var oldestWeeklyRequestAt: Date?
}

struct QuotaResetInfo {
    let resetDate: Date
    let isExhausted: Bool
}

/// Parses quota error messages to extract reset time
/// Example: "Your quota will reset after 20h36m33s" -> Date
func parseQuotaReset(from content: String, referenceDate: Date) -> QuotaResetInfo? {
    let patterns = [
        "Your quota will reset after",
        "quota will reset after",
        "exhausted your capacity"
    ]

    // Check if this is a quota error
    let isQuotaError = patterns.contains { content.contains($0) }
    guard isQuotaError || content.contains("TerminalQuotaError") else {
        return nil
    }

    // Parse time duration from message using regex (e.g., "20h36m33s" or "20h 36m 33s")
    let pattern = "(\\d+)h\\s*(\\d+)m\\s*(\\d+)s"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
        return nil
    }

    let range = NSRange(content.startIndex..., in: content)
    if let match = regex.firstMatch(in: content, options: [], range: range) {
        let hourRange = match.range(at: 1)
        let minuteRange = match.range(at: 2)
        let secondRange = match.range(at: 3)

        guard let hours = Int(content[Range(hourRange, in: content)!]),
              let minutes = Int(content[Range(minuteRange, in: content)!]),
              let seconds = Int(content[Range(secondRange, in: content)!]) else {
            return nil
        }

        let totalSeconds = hours * 3600 + minutes * 60 + seconds
        let resetDate = referenceDate.addingTimeInterval(TimeInterval(totalSeconds))

        return QuotaResetInfo(resetDate: resetDate, isExhausted: true)
    }

    return nil
}

/// Formats a model name for display (e.g., "gemini-3.1-flash-lite-preview" -> "Flash Lite")
func formatModelName(_ modelName: String) -> String {
    let lowercased = modelName.lowercased()

    if lowercased.contains("flash-lite") {
        return "Flash Lite"
    } else if lowercased.contains("flash") {
        return "Flash"
    } else if lowercased.contains("pro") {
        return "Pro"
    } else if lowercased.contains("ultra") {
        return "Ultra"
    } else {
        // Extract version number if present
        let components = modelName.split(separator: "-")
        if let lastComponent = components.last {
            return String(lastComponent).capitalized
        }
        return modelName
    }
}

struct GeminiLimitProfile {
    let dailyRequestLimit: Double
    let weeklyRequestLimit: Double
    let flashRequestLimit: Double
    let flashLiteRequestLimit: Double
    let proRequestLimit: Double

    func modelRequestLimit(for modelName: String) -> Double {
        switch formatModelName(modelName) {
        case "Flash Lite":
            return flashLiteRequestLimit
        case "Pro", "Ultra":
            return proRequestLimit
        default:
            return flashRequestLimit
        }
    }

    static let conservative = GeminiLimitProfile(
        dailyRequestLimit: 1000,
        weeklyRequestLimit: 7000,
        flashRequestLimit: 1000,
        flashLiteRequestLimit: 1000,
        proRequestLimit: 50
    )

    static let standard = GeminiLimitProfile(
        dailyRequestLimit: 1500,
        weeklyRequestLimit: 10500,
        flashRequestLimit: 1500,
        flashLiteRequestLimit: 1500,
        proRequestLimit: 50
    )

    static let highThroughput = GeminiLimitProfile(
        dailyRequestLimit: 3000,
        weeklyRequestLimit: 21000,
        flashRequestLimit: 3000,
        flashLiteRequestLimit: 3000,
        proRequestLimit: 300
    )
}

enum GeminiLimitPreset: String, CaseIterable, Identifiable {
    case automatic
    case standard
    case highThroughput
    case conservative

    static let storageKey = "geminiLimitPreset"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic:
            return "Automatic"
        case .standard:
            return "Google Account"
        case .highThroughput:
            return "Google Workspace / Vertex"
        case .conservative:
            return "API Key / Free Tier"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            return "Uses detected Gemini auth and email domain. Personal Google accounts default to Google Account ceilings, workspace domains default to Google Workspace / Vertex ceilings, and API key auth defaults to API Key / Free Tier ceilings."
        case .standard:
            return "Google Account ceilings: Flash + Flash Lite 1.5K/day, Pro 50/day, Weekly 10.5K."
        case .highThroughput:
            return "Google Workspace / Vertex ceilings: Flash + Flash Lite 3.0K/day, Pro 300/day, Weekly 21.0K."
        case .conservative:
            return "API Key / Free Tier ceilings: Flash + Flash Lite 1.0K/day, Pro 50/day, Weekly 7.0K."
        }
    }
}

