import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Token Plan web metering (Qwen Model Studio / Xiaomi MiMo)

/// The rolling period a token-plan console's single quota meter covers.
///
/// Model Studio moved its Standard plan from a 7-day rolling quota to a
/// monthly one, and serves both vintages from the same Plan Quota card with
/// the same layout — only the heading and the reset date differ. The period
/// therefore has to be read rather than assumed, because it decides the
/// meter's label, which period bucket it lands in, and how far ahead its
/// reset may legitimately fall.
// MARK: - TokenPlanMeterPeriod
public enum TokenPlanMeterPeriod: String, Sendable, Codable, Equatable {
    case weekly
    case monthly

    /// How far ahead a reset for this period can fall and still be believed.
    ///
    /// The bound is a guard against a subscription *end* date — potentially
    /// years out — being mistaken for the next usage reset, so it sits just
    /// past one full period rather than at a round number.
    var maximumResetLeadTime: TimeInterval {
        switch self {
        case .weekly:  return 8 * 24 * 60 * 60
        case .monthly: return 40 * 24 * 60 * 60
        }
    }
}

/// How a token-plan meter is presented for one period. The label drives both
/// the card's wording and the period bucket it is grouped into, so the two
/// have to agree — a meter labelled "Monthly" but keyed `.weekly` would be
/// filed under Weekly.
public struct TokenPlanWindow: Equatable {
    public let label: String
    public let kind: QuotaWindowKind

    public init(label: String, kind: QuotaWindowKind) {
        self.label = label
        self.kind = kind
    }
}

/// A percent-based plan-quota reading scraped from a token-plan dashboard.
/// These consoles render "Monthly Usage — N% Used" style meters rather than
/// currency balances, so the generic WebBillingClient currency parser does not
/// apply. `meterPeriod` says which rolling window the meter covers, because the
/// same card layout serves both a 7-day and a monthly plan.
public nonisolated struct TokenPlanWebReading: Sendable, Codable {
    public let quotaUsedPercent: Double?
    public let planName: String?
    public let remainingDays: Int?
    public let periodEnd: Date?
    /// Banked usage-limit resets the console offers to redeem ("Reset ⓘ 1
    /// available"); nil when the source did not show the figure.
    public let resetAvailableCount: Int?
    /// The period the meter itself reports, or nil when the source gave no
    /// signal — callers then fall back to the provider's default.
    public let meterPeriod: TokenPlanMeterPeriod?

    public init(
        quotaUsedPercent: Double?,
        planName: String?,
        remainingDays: Int?,
        periodEnd: Date?,
        resetAvailableCount: Int? = nil,
        meterPeriod: TokenPlanMeterPeriod? = nil
    ) {
        self.quotaUsedPercent = quotaUsedPercent
        self.planName = planName
        self.remainingDays = remainingDays
        self.periodEnd = periodEnd
        self.resetAvailableCount = resetAvailableCount
        self.meterPeriod = meterPeriod
    }

    public var isEmpty: Bool {
        quotaUsedPercent == nil && planName == nil && remainingDays == nil && periodEnd == nil
    }
}

public enum TokenPlanResetDatePolicy: Sendable, Equatable {
    case usageResetOnly
    case planEndFallback
}


#if os(macOS)
#endif


public struct MimoProviderClient: ProviderClient {
    public let providerID: ProviderID = .mimo

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await tokenPlanSnapshot(
            providerID: .mimo,
            credentials: credentials,
            dashboardURL: URL(string: "https://platform.xiaomimimo.com/console/plan-manage")!,
            cookieField: SpendProviderCredentialField.mimoCookieHeader,
            resetDatePolicy: .planEndFallback,
            windowLabel: "Plan Quota",
            windowKind: .monthly,
            defaultPlanName: "MiMo Plan"
        )
    }
}

/// Coordinates for one Model Studio console-gateway API.
///
/// The console reaches its own backend through a CLI gateway that takes the
/// target API as an RPC name. Region and site pick the gateway host and action:
/// `ap-southeast-1` on the international site answers on
/// `bailian-singapore-cs.alibabacloud.com` / `IntlBroadScopeAspnGateway`.
struct TokenPlanConsoleAPI {
    let host: String
    let action: String
    let region: String
    let api: String
    let referer: String

    static let qwenPersonalUsage = TokenPlanConsoleAPI(
        host: "bailian-singapore-cs.alibabacloud.com",
        action: "IntlBroadScopeAspnGateway",
        region: "ap-southeast-1",
        api: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage",
        referer: "https://modelstudio.console.alibabacloud.com/"
    )

    /// The personal plan's subscription record on the same gateway; the
    /// console's Plan Quota card draws its reset allowance from here.
    static let qwenPersonalSubscription = TokenPlanConsoleAPI(
        host: "bailian-singapore-cs.alibabacloud.com",
        action: "IntlBroadScopeAspnGateway",
        region: "ap-southeast-1",
        api: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/subscription",
        referer: "https://modelstudio.console.alibabacloud.com/"
    )

    /// The banked reset cards the Plan Quota card's "{n} available" badge
    /// counts. The badge is the length of this list, not a field on the
    /// subscription record, so this is the authoritative source for it.
    static let qwenPersonalResetCards = TokenPlanConsoleAPI(
        host: "bailian-singapore-cs.alibabacloud.com",
        action: "IntlBroadScopeAspnGateway",
        region: "ap-southeast-1",
        api: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/reset-card/list",
        referer: "https://modelstudio.console.alibabacloud.com/"
    )

    var subscriptionSibling: TokenPlanConsoleAPI? {
        api == Self.qwenPersonalUsage.api ? Self.qwenPersonalSubscription : nil
    }

    /// The reset-card list sits beside the usage API the same way.
    var resetCardSibling: TokenPlanConsoleAPI? {
        api == Self.qwenPersonalUsage.api ? Self.qwenPersonalResetCards : nil
    }
}

/// Chooses which failure to report when both token-plan sources missed.
///
/// The kind decides, not the order the sources ran in. A rejected credential is
/// the more useful verdict because the user can act on it, so it wins whichever
/// side it came from; when neither side has one, the page's own error is more
/// specific, since the page is what the user is being asked to look at. Getting
/// this backwards is the bug this replaced: the API's credential rejection used
/// to be thrown from inside the fetch, so the scrape never ran and a readable
/// page was reported as "Parse error: Qwen console session expired".
enum TokenPlanFailureChoice {
    static func preferred(scrape: Error, api: Error?) -> Error {
        if (scrape as? ProviderFetchError)?.isCredentialFailure == true { return scrape }
        if let api, (api as? ProviderFetchError)?.isCredentialFailure == true { return api }
        return scrape
    }
}

