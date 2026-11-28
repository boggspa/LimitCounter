import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokLocalBillingLogReader

nonisolated enum GrokLocalBillingLogReader {

    static func latestSnapshot(rootURL: URL, now: Date = Date()) -> GrokUsageSnapshot? {
        let logURL = rootURL.appendingPathComponent("logs/unified.jsonl")
        guard let text = readTailText(from: logURL) else {
            return nil
        }

        let decoder = JSONDecoder()
        let entries = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line -> BillingLogEntry? in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? decoder.decode(BillingLogEntry.self, from: data)
            }

        for index in entries.indices.reversed() {
            let entry = entries[index]
            guard entry.messageContainsBillingConfig else {
                continue
            }
            let priorUsage = mostRecentUsagePercent(
                before: index,
                in: entries,
                matchingPeriodOf: entry
            )
            if let snapshot = snapshot(from: entry, priorUsageInSamePeriod: priorUsage, now: now) {
                return snapshot
            }
        }

        return nil
    }










}

