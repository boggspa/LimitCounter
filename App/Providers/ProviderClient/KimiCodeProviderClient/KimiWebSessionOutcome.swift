import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiWebSessionOutcome

/// What the kimi.ai web session answered, and why an asked-for half is
/// missing when it is.
nonisolated struct KimiWebSessionOutcome {
    var reading: KimiWebUsageReading?
    var failure: String?

    /// This outcome with another pass's halves and reasons added.
    func adding(_ other: KimiWebSessionOutcome) -> KimiWebSessionOutcome {
        var combined = reading ?? KimiWebUsageReading()
        combined.monthly = combined.monthly ?? other.reading?.monthly
        combined.fiveHour = combined.fiveHour ?? other.reading?.fiveHour
        let failures = [failure, other.failure].compactMap { $0 }
        return KimiWebSessionOutcome(
            reading: combined.monthly == nil && combined.fiveHour == nil ? nil : combined,
            failure: failures.isEmpty ? nil : failures.joined(separator: "; ")
        )
    }
}

