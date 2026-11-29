import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseLocalUsageReader

extension MuseLocalUsageReader {

    struct DailyKey: Hashable {
        let date: Date
        let model: String
    }
    struct DailyValue {
        var input = 0.0
        var output = 0.0
        var cached = 0.0
        var requests = 0.0
        var cost = 0.0
    }
    static let maxSessionFiles = 5_000
    /// Full-file read / streaming prefix budget.
    static let maxPrefixBytes = 8 * 1_024 * 1_024
    /// Skip session files larger than this entirely.
    static let maxHardSkipBytes = 32 * 1_024 * 1_024
    static let parseCacheProvider = "museSession"
}
