import Foundation








// MARK: - AntigravityUsageCache

actor AntigravityUsageCache {
    static let shared = AntigravityUsageCache()

    private struct Entry {
        var observation: AntigravityUsageObservation?
        var fetchedAt: Date?
        var lastAttemptAt: Date?
        var cadenceIndex = 0
    }

    // Each granted CLI session keeps its own quota and refresh cadence.
    private var entries: [URL: Entry] = [:]

    func cachedObservation(for tokenFileURL: URL) -> AntigravityUsageObservation? {
        entries[tokenFileURL]?.observation
    }

    /// Manual refreshes always proceed. Autonomous refreshes follow the
    /// 4→7→16→3→21 minute cadence loop.
    func beginFetch(for tokenFileURL: URL, userInitiated: Bool, now: Date = Date()) -> Bool {
        var entry = entries[tokenFileURL] ?? Entry()
        if !userInitiated {
            guard AntigravityRefreshCadence.isDue(
                now: now,
                cadenceIndex: entry.cadenceIndex,
                fetchedAt: entry.fetchedAt,
                lastAttemptAt: entry.lastAttemptAt
            ) else {
                return false
            }
        }
        entry.lastAttemptAt = now
        entries[tokenFileURL] = entry
        return true
    }

    func store(_ value: AntigravityUsageObservation, for tokenFileURL: URL, at date: Date = Date()) {
        var entry = entries[tokenFileURL] ?? Entry()
        entry.observation = value
        entry.fetchedAt = date
        entry.cadenceIndex = AntigravityRefreshCadence.nextIndex(after: entry.cadenceIndex)
        entries[tokenFileURL] = entry
    }
}

