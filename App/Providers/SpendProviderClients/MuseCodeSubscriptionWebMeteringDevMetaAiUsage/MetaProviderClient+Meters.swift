import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MetaProviderClient (extension)

extension MetaProviderClient {
    struct MuseSubscriptionMeterAssembly {
        let windows: [QuotaWindow]
        let planName: String?
    }
    /// Builds the subscription meters from the best source available per
    /// field: the local CLI first, then the live (or cadence-cached) web
    /// reading, then the values captured by the import sheet — so a partial
    /// parse from any one source cannot blank a meter.
    static func museSubscriptionMeters(
        cli: MuseCliSubscriptionReading?,
        live: MuseSubscriptionWebReading?,
        cached: MuseSubscriptionWebReading?,
        now: Date
    ) -> MuseSubscriptionMeterAssembly {
        let currentPercent = cli?.currentUsedPercent
            ?? live?.currentUsedPercent
            ?? cached?.currentUsedPercent
        let weeklyPercent = cli?.weeklyUsedPercent
            ?? live?.weeklyUsedPercent
            ?? cached?.weeklyUsedPercent
        let planName = cli?.planName ?? live?.planName ?? cached?.planName

        let currentFromCli = cli?.currentUsedPercent != nil
        let weeklyFromCli = cli?.weeklyUsedPercent != nil

        // Each reset belongs to whichever source supplied that meter.
        let webCurrentReset = live?.currentUsedPercent != nil ? live?.currentResetAt : nil
        let currentReset = acceptedCurrentReset(
            currentFromCli
                ? cli?.currentResetAt
                : (webCurrentReset ?? cached?.currentResetAt ?? live?.currentResetAt),
            now: now
        )
        let webWeeklyReset = live?.weeklyUsedPercent != nil ? live?.weeklyResetAt : nil
        let weeklyReset = acceptedWeeklyReset(
            weeklyFromCli
                ? cli?.weeklyResetAt
                : (webWeeklyReset ?? cached?.weeklyResetAt ?? live?.weeklyResetAt),
            now: now
        )

        func subtitle(fromCli: Bool, live liveValue: Double?) -> String {
            if fromCli { return "Muse Code subscription — local CLI" }
            if liveValue != nil { return "Muse Code subscription — dev.meta.ai/usage" }
            return "Muse Code subscription — captured at import"
        }

        var windows: [QuotaWindow] = []
        if let currentPercent {
            windows.append(
                QuotaWindow(
                    label: "Current usage",
                    windowKind: .session,
                    used: currentPercent,
                    total: 100,
                    resetDate: currentReset,
                    unit: "%",
                    subtitle: subtitle(fromCli: currentFromCli, live: live?.currentUsedPercent)
                )
            )
        }
        if let weeklyPercent {
            windows.append(
                QuotaWindow(
                    label: "Weekly limit",
                    windowKind: .weekly,
                    used: weeklyPercent,
                    total: 100,
                    resetDate: weeklyReset,
                    unit: "%",
                    subtitle: subtitle(fromCli: weeklyFromCli, live: live?.weeklyUsedPercent)
                )
            )
        }
        return MuseSubscriptionMeterAssembly(windows: windows, planName: planName)
    }
}
