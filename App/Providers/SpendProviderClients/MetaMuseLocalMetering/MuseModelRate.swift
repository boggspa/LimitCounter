import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Meta / Muse local metering

// MARK: - MuseModelRate
struct MuseModelRate: Equatable {
    let inputUsdPerMillion: Double
    let outputUsdPerMillion: Double
    let cachedUsdPerMillion: Double
    let currency: String

    static let sparkDefault = MuseModelRate(
        inputUsdPerMillion: 1.25,
        outputUsdPerMillion: 4.25,
        cachedUsdPerMillion: 0.15,
        currency: "USD"
    )

    /// Baked-in rates for muse-spark-1.2 / muse-default / any muse-* id.
    static func defaultRate(for modelId: String?) -> MuseModelRate {
        let id = modelId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if id.isEmpty || id.hasPrefix("muse-") || id == "muse-default" || id == "muse-spark-1.2" {
            return .sparkDefault
        }
        return .sparkDefault
    }
}







