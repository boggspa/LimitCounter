import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


#if os(macOS)
// MARK: - TokenPlanRenderedPageReader

/// Loads the same browser session used during import.
@MainActor
enum TokenPlanRenderedPageReader {
    static func read(url: URL, cookieHeader: String, resetDatePolicy: TokenPlanResetDatePolicy) async -> TokenPlanWebReading? {
        guard let text = try? await ImportedSessionPageReader.read(url: url, cookieHeader: cookieHeader, isReady: {
            TokenPlanWebClient.parse(html: $0, resetDatePolicy: resetDatePolicy)?.quotaUsedPercent != nil
        }) else { return nil }
        return TokenPlanWebClient.parse(html: text, resetDatePolicy: resetDatePolicy)
    }
}
#endif
