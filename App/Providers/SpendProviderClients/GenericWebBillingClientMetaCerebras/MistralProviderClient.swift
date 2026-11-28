import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Generic Web Billing Client (Meta / Cerebras)

/// A balance reading scraped from a provider's billing page. `balance` is the
/// current available credit; `spend` is the billing-period spend when the page
/// exposes it; `periodEnd` is the next reset when the page exposes it.
// MARK: - MistralProviderClient

public struct MistralProviderClient: AccountScopedProviderClient {
    public let providerID: ProviderID = .mistral

    private let webClient: MistralWebSubscriptionClient
    private let readingDefaults: UserDefaults?

    public init() {
        self.init(webClient: MistralWebSubscriptionClient(), readingDefaults: nil)
    }

    /// `readingDefaults` holds the last web readings and the anchor
    /// watermarks; `nil` is the app group.
    init(webClient: MistralWebSubscriptionClient, readingDefaults: UserDefaults?) {
        self.webClient = webClient
        self.readingDefaults = readingDefaults
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.mistral), userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let now = Date()
        // ~/.vibe records sessions but not the account that ran them, so it
        // belongs to the primary account; a second account reads a folder
        // only when it was given one of its own.
        #if os(macOS)
        let fallback: URL? = account.isPrimary
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vibe", isDirectory: true)
            : nil
        #else
        let fallback: URL? = nil
        #endif
        let access = SecurityScopedCredentialAccess.resolve(credentials: credentials, fallbackURL: fallback)
        defer { access?.stop() }
        let local = access.flatMap { MistralVibeUsageReader.read(rootURL: $0.url, now: now) }
        let fields = credentials?.extraFields ?? [:]
        let token = credentials?.normalizedAccessToken
        let admin: MistralAdminUsageResult? = if let token, !token.isEmpty {
            await MistralAdminUsageClient().fetch(apiKey: token, now: now)
        } else {
            nil
        }
        let webSessionCookie = fields["mistralCookieHeader"] ?? fields["mistralCookie"]
        let webOutcome: MistralWebSubscriptionOutcome? = if let webSessionCookie, !webSessionCookie.isEmpty {
            await webClient.fetch(
                cookieHeader: webSessionCookie,
                now: now,
                persistCookieHeader: {
                    await persistImportedCookieHeader(
                        $0,
                        account: account,
                        field: "mistralCookieHeader"
                    )
                }
            )
        } else {
            nil
        }

        switch webOutcome {
        case .reading(let reading):
            MistralWebReadingCache.save(reading, fetchedAt: now, for: account, defaults: readingDefaults)
            print("[MistralProvider] \(account.rawValue) web parse api=\(reading.apiSpent.map { String($0) } ?? "nil") vibe=\(reading.vibeSpent.map { String($0) } ?? "nil")")
        case .signedOut:
            print("[MistralProvider] \(account.rawValue) web session signed out")
        case .unreadable(let reason):
            print("[MistralProvider] \(account.rawValue) web page unreadable: \(reason)")
        case nil:
            break
        }
        let web = Self.resolveWebReading(
            outcome: webOutcome,
            cached: webOutcome?.reading == nil
                ? MistralWebReadingCache.load(for: account, defaults: readingDefaults)
                : nil,
            now: now
        )

        let assembly = Self.assembleMeters(
            webResult: web.reading,
            admin: admin,
            local: local,
            fields: fields,
            fallbackManualAllowance: positiveDouble(credentials?.normalizedAccountIdentifier),
            // The monthly budget is set once per provider, for the primary
            // account; it says nothing about another account's plan.
            budgetUSD: account.isPrimary
                ? ProviderMonthlyBudgetStore.nonisolatedBudgetUSD(for: .mistral)
                : nil,
            now: now,
            account: account,
            staleWebReadingNote: web.staleSince.map { "Last reading \(Self.readingStamp($0))" },
            watermarkDefaults: readingDefaults
        )
        let windows = assembly.windows
        let signals = web.signals + assembly.signals
        var stats: [QuotaStat] = []

        if let admin, let vibeSpend = admin.vibeSpend {
            stats.append(
                QuotaStat(
                    label: admin.totalSpendIsComplete ? "Vibe portion" : "Vibe usage",
                    value: vibeSpend,
                    unit: admin.currency,
                    subtitle: "Official Admin API"
                )
            )
        }

        if let local {
            stats.append(contentsOf: [
                QuotaStat(
                    label: "Local 30D cost",
                    value: local.last30DaysCostUSD,
                    unit: "USD",
                    subtitle: "TaskWraith-style chars÷4 × catalogue"
                ),
                QuotaStat(label: "Input tokens", value: local.inputTokens, unit: "tokens", subtitle: "Estimated"),
                QuotaStat(label: "Output tokens", value: local.outputTokens, unit: "tokens", subtitle: "Estimated")
            ])
        }

        guard !windows.isEmpty || local != nil else {
            // Nothing current to stand in: the coordinator keeps the last
            // snapshot on screen and files this against the account.
            if web.signedOut {
                throw ProviderFetchError.credentialExpired(
                    "admin.mistral.ai signed this account out. Import its session again in Settings."
                )
            }
            throw ProviderFetchError.notConfigured
        }
        return QuotaSnapshot(
            providerID: .mistral,
            displayName: ProviderID.mistral.snapshotDisplayName,
            planName: assembly.planName ?? (admin == nil ? "Vibe" : "Admin API"),
            windows: windows,
            stats: stats,
            signals: signals,
            events: local?.events ?? [],
            analyticsBuckets: local?.analyticsBuckets ?? [],
            fetchState: .success,
            // Meters standing in from an earlier reading are that old, and the
            // card's age stamp should say so.
            fetchedAt: web.staleSince ?? now
        )
    }
}








