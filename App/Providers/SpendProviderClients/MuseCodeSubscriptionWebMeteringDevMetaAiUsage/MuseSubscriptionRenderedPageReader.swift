import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


#if os(macOS)
// MARK: - MuseSubscriptionRenderedPageReader

/// Uses the persistent console session, including refreshed cookies and local storage.
@MainActor
enum MuseSubscriptionRenderedPageReader {
    static func read(url: URL, cookieHeader: String, now: Date) async -> MuseSubscriptionWebReading? {
        guard let text = try? await ImportedSessionPageReader.read(url: url, cookieHeader: cookieHeader, isReady: {
            let reading = MuseSubscriptionWebClient.parse(renderedText: $0, now: now)
            return reading?.currentUsedPercent != nil && reading?.weeklyUsedPercent != nil
        }) else { return nil }
        return MuseSubscriptionWebClient.parse(renderedText: text, now: now)
    }
}
#endif
