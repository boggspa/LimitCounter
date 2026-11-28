import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - TokenPlanResetAvailabilityReader

/// Reads the banked reset count Model Studio shows on its Plan Quota card
/// ("Reset ⓘ 1 available") at a slower cadence than the meter itself: the
/// reset-card list first, then the subscription record, then the rendered
/// page. A successful read is good for half an hour, a miss is retried after
/// ten minutes.
enum TokenPlanResetAvailabilityReader {
    private static let refreshInterval: TimeInterval = 30 * 60
    private static let retryInterval: TimeInterval = 10 * 60
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    private struct Cache: Codable {
        let count: Int?
        let checkedAt: Date
    }

    static func availableCount(
        providerID: ProviderID,
        pageURL: URL,
        cookieHeader: String,
        subscriptionAPI: TokenPlanConsoleAPI?,
        resetCardAPI: TokenPlanConsoleAPI? = nil,
        now: Date = Date()
    ) async -> Int? {
        let key = "\(providerID.rawValue).resetAvailability.v1"
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cached = defaults.data(forKey: key).flatMap { try? decoder.decode(Cache.self, from: $0) }
        if let cached {
            let interval = cached.count == nil ? retryInterval : refreshInterval
            if now.timeIntervalSince(cached.checkedAt) < interval {
                return cached.count
            }
        }

        var count: Int?
        // The badge counts the reset-card list, so ask for that first. The
        // subscription scan stays as a fallback because its field name was
        // never confirmed against the live payload.
        if let resetCardAPI {
            let cards = try? await TokenPlanConsoleAPIClient.resetCardCount(resetCardAPI, cookieHeader: cookieHeader)
            // Only a positive count is trusted. This endpoint's request shape
            // has not been confirmed against a live capture, so an empty list
            // may mean "no params" rather than "no banked resets" — and a
            // confident zero would skip the two sources that do work and hide
            // the pill for the next half hour.
            count = (cards ?? 0) > 0 ? cards : nil
        }
        if count == nil, let subscriptionAPI {
            count = try? await TokenPlanConsoleAPIClient.resetAvailableCount(subscriptionAPI, cookieHeader: cookieHeader)
        }
        #if os(macOS)
        if count == nil {
            let text = try? await ImportedSessionPageReader.read(url: pageURL, cookieHeader: cookieHeader) { html in
                let reading = TokenPlanWebClient.parse(html: html, resetDatePolicy: .usageResetOnly)
                return reading?.resetAvailableCount != nil || reading?.quotaUsedPercent != nil
            }
            count = text.flatMap { TokenPlanWebClient.parse(html: $0, resetDatePolicy: .usageResetOnly)?.resetAvailableCount }
        }
        #endif

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(Cache(count: count, checkedAt: now)) {
            defaults.set(data, forKey: key)
        }
        print("[TokenPlanResetAvailability] \(providerID.rawValue): \(count.map(String.init) ?? "unknown") banked reset(s)")
        return count ?? cached?.count
    }
}

