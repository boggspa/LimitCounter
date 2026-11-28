import Combine
import Foundation

// MARK: - Detector

/// Turns successive quota readings into classified reset events.
///
/// The previous detector compared one reading with the one before it and
/// fired on anything that looked like a drop. Two things made that noisy:
/// a rolling window whose reset estimate drifts forward while usage is low
/// read as "reset window restarted" on every refresh (six Codex Spark
/// "early resets" in five days), and a scraped meter that flapped between
/// 0% and 100% produced a fresh alert per flap (five Qwen "resets" in an
/// hour). This detector keeps a short observation trail per window, treats
/// a drop as *pending* until the next reading confirms it held, never counts
/// reset-date movement as a reset on its own, requires a sibling window or a
/// provider-reported credit before believing a five-hour window reset
/// early, and rate-limits confirmed resets to one per window per day.
///
/// Provider-reported reset credits (Codex today, Qwen's console count) are
/// diffed first, so a weekly window that restarts in the same sweep a credit
/// disappears is classified as a redeemed banked reset rather than a gift.
///
/// Pure: `observe` maps (snapshot, state) to (state, signals, events) and
/// keeps no storage of its own, which is what makes it testable.
public struct QuotaResetDetector {







    public static let bankedResetWindowLabel = "Banked reset"

    public let configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: Observe


}

