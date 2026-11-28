import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OpenRouterCreditsReading

/// What `/api/v1/credits` said, if it was asked.
enum OpenRouterCreditsReading: Equatable {
    /// No management key to ask with.
    case unavailable
    case read(OpenRouterCredits)
    /// OpenRouter refused the management key.
    case rejected
    /// The request failed or returned something unreadable.
    case failed
}

