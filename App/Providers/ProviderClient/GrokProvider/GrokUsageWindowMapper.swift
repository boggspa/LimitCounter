import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokUsageWindowMapper

nonisolated enum GrokUsageWindowMapper {
    static func usageCreditBalances(from snapshot: GrokUsageSnapshot) -> [QuotaBalance] {
        guard snapshot.isObserved, let amount = snapshot.prepaidBalanceUSD,
              amount.isFinite, amount >= 0 else { return [] }
        return [QuotaBalance(label: "Usage Credits", amount: amount, unit: "USD",
                             subtitle: "Remaining purchased credits reported by Grok")]
    }

}

