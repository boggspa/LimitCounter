import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - QwenProviderClient

public struct QwenProviderClient: ProviderClient {
    public let providerID: ProviderID = .qwen

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await tokenPlanSnapshot(
            providerID: .qwen,
            credentials: credentials,
            dashboardURL: URL(string: "https://modelstudio.console.alibabacloud.com/ap-southeast-1?tab=plan&productCode=p_efm#/efm/subscription/token-plan/personal")!,
            cookieField: SpendProviderCredentialField.qwenCookieHeader,
            resetDatePolicy: .usageResetOnly,
            // The Standard plan's quota is monthly now, so that is the default;
            // an account still on the old rolling window is detected and
            // labelled from the console instead.
            windowLabel: "Monthly Usage",
            windowKind: .monthly,
            defaultPlanName: "Token Plan",
            consoleUsageAPI: .qwenPersonalUsage,
            periodWindows: [
                .monthly: TokenPlanWindow(label: "Monthly Usage", kind: .monthly),
                .weekly: TokenPlanWindow(label: "7-Day Quota", kind: .weekly)
            ]
        )
    }
}

