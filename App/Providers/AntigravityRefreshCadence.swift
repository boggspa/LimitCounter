import Foundation







// MARK: - AntigravityRefreshCadence

/// Autonomous Antigravity quota refresh cadence (minutes): 4 → 7 → 16 → 3 → 21 → loop.
enum AntigravityRefreshCadence {
    static let intervalsMinutes: [Int] = [4, 7, 16, 3, 21]

    static var intervals: [TimeInterval] {
        intervalsMinutes.map { TimeInterval($0 * 60) }
    }

    static func interval(at index: Int) -> TimeInterval {
        let steps = intervals
        guard !steps.isEmpty else { return 4 * 60 }
        let normalized = ((index % steps.count) + steps.count) % steps.count
        return steps[normalized]
    }

    static func nextIndex(after index: Int) -> Int {
        let count = max(intervals.count, 1)
        return (index + 1) % count
    }

    /// Whether an autonomous refresh is due given the current cadence step.
    static func isDue(
        now: Date,
        cadenceIndex: Int,
        fetchedAt: Date?,
        lastAttemptAt: Date?
    ) -> Bool {
        let required = interval(at: cadenceIndex)
        guard let reference = fetchedAt ?? lastAttemptAt else { return true }
        return now.timeIntervalSince(reference) >= required
    }
}

