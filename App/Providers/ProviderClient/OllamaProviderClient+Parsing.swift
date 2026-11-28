import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OllamaProviderClient (extension)

extension OllamaProviderClient {

    func normalizeCookie(_ input: String) -> String {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Cookie:") {
            trimmed = trimmed.replacingOccurrences(of: "Cookie:", with: "").trimmingCharacters(in: .whitespaces)
        }
        if trimmed.contains("__Secure-session=") {
            return trimmed
        }
        return "__Secure-session=\(trimmed)"
    }

    func parseOllamaSettingsHTML(
        _ html: String,
        fetchedAt: Date,
        defaults: UserDefaults? = nil
    ) throws -> QuotaSnapshot {
        if html.contains("Sign in to Ollama") || (html.contains("/login") && !looksLikeSignedInOllamaSettings(html)) {
            throw ProviderFetchError.credentialExpired("Ollama session cookie expired or invalid. Please update in settings.")
        }

        var windows: [QuotaWindow] = []

        let (sessionChunk, weeklyChunk, includedChunk, monthlyChunk) = extractSections(from: html)
        let renderedText = normalizedRenderedText(from: html)
        let (renderedSessionChunk, renderedWeeklyChunk, renderedIncludedChunk, renderedMonthlyChunk) = extractSections(from: renderedText)
        // The weekly-limit banner sits between the two usage headings, so it is
        // detected once against the whole usage region and attributed to the
        // weekly window rather than whichever chunk it happens to land in.
        let banner = parseWeeklyLimitBanner(
            in: (sessionChunk ?? "") + (weeklyChunk ?? ""),
            now: fetchedAt
        ) ?? parseWeeklyLimitBanner(
            in: (renderedSessionChunk ?? "") + (renderedWeeklyChunk ?? ""),
            now: fetchedAt
        )

        // Newer paid pages ("Included usage Pro") replace the legacy percent
        // meters with a single monthly dollar budget: "Monthly usage
        // $0 of $60 used". Parse it first so it wins over any stale
        // Session/Weekly percent meters, which remain the fallback for
        // pages that still expose them.
        let monthlyDollarMetric = (monthlyChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (renderedMonthlyChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (includedChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (renderedIncludedChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
        if let monthlyDollarMetric {
            var resetDate = monthlyDollarMetric.resetDate
            if let candidate = resetDate {
                resetDate = OllamaWeeklyResetStore.stabilizedMonthlyResetDate(
                    candidate: candidate,
                    now: fetchedAt,
                    defaults: defaults
                )
            }
            windows.append(
                QuotaWindow(
                    label: "Monthly usage",
                    windowKind: .monthly,
                    used: monthlyDollarMetric.used,
                    total: monthlyDollarMetric.total,
                    resetDate: resetDate,
                    unit: "USD",
                    subtitle: monthlyDollarMetric.resetDescription ?? "Monthly included usage"
                )
            )
        }

        if let sessionChunk {
            let cleanedChunk = banner == nil ? sessionChunk : removingWeeklyBannerPhrases(from: sessionChunk)
            let sessionMetric = parseMetricFromChunk(cleanedChunk, isWeekly: false, now: fetchedAt)
            let renderedSessionMetric = renderedSessionChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: false, now: fetchedAt)
            }
            if let sessionMetric = sessionMetric ?? renderedSessionMetric {
                var resetDate = sessionMetric.resetDate ?? renderedSessionMetric?.resetDate
                var resetDescription = sessionMetric.resetDescription ?? renderedSessionMetric?.resetDescription
                if banner != nil, let candidate = resetDate, candidate.timeIntervalSince(fetchedAt) >= 86_400 {
                    resetDate = nil
                    resetDescription = nil
                }
                windows.append(
                    QuotaWindow(
                        label: "Session usage",
                        windowKind: .session,
                        used: sessionMetric.percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: resetDescription ?? (banner == nil ? "5-hour sliding window" : "Blocked until weekly reset")
                    )
                )
            }
        }

        if let weeklyChunk {
            let weeklyMetric = parseMetricFromChunk(weeklyChunk, isWeekly: true, now: fetchedAt)
            let renderedWeeklyMetric = renderedWeeklyChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: true, now: fetchedAt)
            }
            if let percent = weeklyMetric?.percent ?? renderedWeeklyMetric?.percent ?? (banner == nil ? nil : 100) {
                var resetDate = weeklyMetric?.resetDate ?? renderedWeeklyMetric?.resetDate
                var subtitle = weeklyMetric?.resetDescription
                    ?? renderedWeeklyMetric?.resetDescription
                    ?? "Weekly rolling window"
                if let banner {
                    resetDate = banner.resumeDate ?? resetDate
                    subtitle = "Weekly limit reached"
                }
                if let candidate = resetDate {
                    resetDate = OllamaWeeklyResetStore.stabilizedResetDate(candidate: candidate, now: fetchedAt, defaults: defaults)
                }
                windows.append(
                    QuotaWindow(
                        label: "Weekly usage",
                        windowKind: .weekly,
                        used: percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: subtitle
                    )
                )
            }
        }

        let hasMonthlyDollarMeter = windows.contains { $0.windowKind == .monthly }
        let parsedPaidMeter = windows.contains { $0.windowKind == .session || $0.windowKind == .weekly }
        if !parsedPaidMeter, !hasMonthlyDollarMeter, let includedChunk {
            let includedMetric = parseMetricFromChunk(includedChunk, isWeekly: false, now: fetchedAt)
            let renderedIncludedMetric = renderedIncludedChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: false, now: fetchedAt)
            }
            if let includedMetric = includedMetric ?? renderedIncludedMetric {
                var resetDate = includedMetric.resetDate ?? renderedIncludedMetric?.resetDate
                let subtitle = includedMetric.resetDescription
                    ?? renderedIncludedMetric?.resetDescription
                    ?? "Monthly included usage"
                if let candidate = resetDate {
                    resetDate = OllamaWeeklyResetStore.stabilizedMonthlyResetDate(
                        candidate: candidate,
                        now: fetchedAt,
                        defaults: defaults
                    )
                }
                windows.append(
                    QuotaWindow(
                        label: "Free usage",
                        windowKind: .monthly,
                        used: includedMetric.percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: subtitle
                    )
                )
            }
        }

        guard !windows.isEmpty else {
            if html.contains("Sign in") || html.contains("Log in") {
                throw ProviderFetchError.credentialExpired("Ollama session cookie expired. Please update in settings.")
            }
            throw ProviderFetchError.parsingError("Could not find Session, Weekly, Free, or Monthly usage on ollama.com/settings")
        }

        return QuotaSnapshot(
            providerID: .ollama,
            displayName: "Ollama",
            planName: extractOllamaPlanName(from: html, renderedText: renderedText),
            windows: windows,
            stats: [],
            balances: [],
            signals: [],
            events: [],
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }
}
