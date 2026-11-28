import Foundation

// MARK: - Quota Window Formatting

enum QuotaWindowFormatting {
    /// Short reset countdown ("in 3d" -> "3d"), nil when the window never resets.
    static func compactResetText(for window: QuotaWindow) -> String? {
        guard let resetDate = window.resetDate else { return nil }
        let text = resetDate.countdownString
        return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
    }
}
