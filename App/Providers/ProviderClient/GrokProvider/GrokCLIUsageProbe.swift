import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokCLIUsageProbe

enum GrokCLIUsageProbe {
    static func fetchSnapshot(credentials: ProviderCredential?) async -> GrokUsageSnapshot? {
        #if os(macOS)
        guard let access = GrokCLIUsageAccess.resolve(credentials: credentials) else {
            return nil
        }
        defer { access.stop() }
        let cliSnapshot = runGrokUsageProbe(binaryURL: access.binaryURL, grokHomeURL: access.rootURL)
        let billingSnapshot = GrokLocalBillingLogReader.latestSnapshot(rootURL: access.rootURL)
        if var billingSnapshot,
           GrokUsageWindowMapper.quotaWindow(from: billingSnapshot) != nil {
            // Older log schemas can omit a balance that the same CLI probe displayed.
            billingSnapshot.prepaidBalanceUSD = billingSnapshot.prepaidBalanceUSD ?? cliSnapshot?.prepaidBalanceUSD
            return billingSnapshot
        }
        return cliSnapshot
        #else
        return nil
        #endif
    }
}

