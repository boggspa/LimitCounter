import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MetaProviderClient (extension)

extension MetaProviderClient {
    /// The current window rolls in hours; a reset beyond a day is a misparse,
    /// and an expired one would zero the meter's fraction.
    static func acceptedCurrentReset(_ candidate: Date?, now: Date) -> Date? {
        guard let candidate,
              candidate > now,
              candidate <= now.addingTimeInterval(25 * 60 * 60) else {
            return nil
        }
        return candidate
    }
    /// Runs the local CLI probe behind its own cadence cache. A manual refresh
    /// re-probes immediately; otherwise the last reading is reused.
    static func probeMuseCli(
        fields: [String: String],
        now: Date,
        userInitiated: Bool
    ) async -> MuseCliSubscriptionReading? {
        #if os(macOS)
        let cache = MuseCliRefreshCache.shared
        switch await cache.decision(now: now, userInitiated: userInitiated) {
        case .cached(let reading):
            return reading
        case .fetch:
            guard let resolved = MuseCliBinaryLocator.resolve(fields: fields) else {
                print("[MuseCliUsage] No runnable `muse` launcher: grant the Muse CLI folder in Settings")
                // Records the attempt so a missing CLI backs off rather than
                // re-resolving on every refresh.
                return await cache.recordResult(nil, now: now)
            }
            print("[MuseCliUsage] Probing subscription meters via \(resolved.url.path)")
            // The probe blocks on a pty read loop; keep it off the cooperative
            // executor so it cannot stall other provider refreshes.
            let reading = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let value = MuseCliUsageProbe.probe(binaryURL: resolved.url, now: now)
                    resolved.stop()
                    continuation.resume(returning: value)
                }
            }
            if let reading {
                print("[MuseCliUsage] Read current=\(reading.currentUsedPercent.map { "\($0)%" } ?? "—") weekly=\(reading.weeklyUsedPercent.map { "\($0)%" } ?? "—")")
            }
            return await cache.recordResult(reading, now: now)
        }
        #else
        return nil
        #endif
    }
    /// Weekly resets more than 8 days out are misparses; expired resets would
    /// zero the meter's fraction, so both render as a meter without a date.
    static func acceptedWeeklyReset(_ candidate: Date?, now: Date) -> Date? {
        guard let candidate,
              candidate > now,
              candidate <= now.addingTimeInterval(8 * 24 * 60 * 60) else {
            return nil
        }
        return candidate
    }
    static func cachedMuseSubscriptionReading(from fields: [String: String]) -> MuseSubscriptionWebReading? {
        let reading = MuseSubscriptionWebReading(
            planName: fields[SpendProviderCredentialField.museCachedPlanName]?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            currentUsedPercent: nonnegativePercent(fields[SpendProviderCredentialField.museCachedCurrentPercent]),
            currentResetAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.museCachedCurrentResetAt]),
            weeklyUsedPercent: nonnegativePercent(fields[SpendProviderCredentialField.museCachedWeeklyPercent]),
            weeklyResetAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.museCachedWeeklyResetAt])
        )
        return reading.isEmpty ? nil : reading
    }
    func observedMonthCostUSD(
        local: MuseLocalUsageSummary?,
        taskWraith: TaskWraithSpendSummary?
    ) -> Double? {
        switch (local?.currentMonthCostUSD, taskWraith?.currentMonthCostUSD) {
        case let (local?, tw?):
            return max(local, tw)
        case let (local?, nil):
            return local
        case let (nil, tw?):
            return tw
        default:
            return nil
        }
    }
    /// Prefer security-scoped bookmark, then customEndpoint, then ~/.local/share/muse.
    func resolveMuseAccess(credentials: ProviderCredential?) -> SecurityScopedCredentialAccess? {
        if let access = SecurityScopedCredentialAccess.resolve(
            credentials: credentials,
            fallbackURL: nil
        ) {
            return access
        }
        let fallback = museDefaultDataHomeURL()
        let sessionsURL = fallback.appendingPathComponent("sessions", isDirectory: true)
        guard FileManager.default.fileExists(atPath: sessionsURL.path) else { return nil }
        return SecurityScopedCredentialAccess(url: fallback, stop: {})
    }
}
