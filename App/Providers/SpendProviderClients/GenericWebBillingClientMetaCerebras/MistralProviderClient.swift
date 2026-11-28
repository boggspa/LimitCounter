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

    struct MeterAssembly {
        let windows: [QuotaWindow]
        let signals: [QuotaSignal]
        let planName: String?
    }

    /// The web reading an account's meters use, and what the card says about
    /// it. A reading from this fetch is used as it is. Otherwise the account's
    /// last reading stands in — a stale tombstone — until its billing period
    /// resets, with a signal naming when it was taken and, when the session
    /// ended, that only a fresh import of this account brings it back.
    struct WebReadingResolution {
        let reading: MistralWebSubscriptionResult?
        /// When `reading` came from the cache, the moment it was taken.
        let staleSince: Date?
        let signals: [QuotaSignal]
        let signedOut: Bool
    }

    /// A transient miss is not worth a signal until the reading standing in
    /// for it is this old; the card's age stamp already shows it.
    static let staleReadingSignalAge: TimeInterval = 60 * 60

    static func resolveWebReading(
        outcome: MistralWebSubscriptionOutcome?,
        cached: MistralWebReadingCache.Entry?,
        now: Date
    ) -> WebReadingResolution {
        guard let outcome else {
            return WebReadingResolution(reading: nil, staleSince: nil, signals: [], signedOut: false)
        }
        if let reading = outcome.reading {
            return WebReadingResolution(reading: reading, staleSince: nil, signals: [], signedOut: false)
        }

        let standIn = cached.flatMap { isCurrent($0, now: now) ? $0 : nil }
        let takenAt = standIn.map { " These meters are the reading from \(readingStamp($0.fetchedAt))." } ?? ""
        var signals: [QuotaSignal] = []
        switch outcome {
        case .signedOut:
            signals.append(
                QuotaSignal(
                    kind: .scheduledReset,
                    title: "Mistral sign-in expired",
                    message: "admin.mistral.ai signed this account out, so its meters cannot refresh.\(takenAt) Import this account's session again in Settings to reconnect it.",
                    severity: .warning,
                    confidence: 1,
                    detectedAt: now
                )
            )
        case .unreadable(let reason):
            if let standIn, now.timeIntervalSince(standIn.fetchedAt) >= staleReadingSignalAge {
                signals.append(
                    QuotaSignal(
                        kind: .scheduledReset,
                        title: "Mistral reading is stale",
                        message: "The subscription page could not be read: \(reason).\(takenAt)",
                        severity: .info,
                        confidence: 1,
                        detectedAt: now
                    )
                )
            }
        case .reading:
            break
        }
        return WebReadingResolution(
            reading: standIn?.reading,
            staleSince: standIn?.fetchedAt,
            signals: signals,
            signedOut: outcome == .signedOut
        )
    }

    /// A reading describes one billing period; once that period resets, its
    /// numbers belong to a month that is over. Without a reset date it is
    /// trusted for the calendar month (UTC) it was taken in.
    static func isCurrent(_ entry: MistralWebReadingCache.Entry, now: Date) -> Bool {
        if let periodEnd = entry.reading.periodEnd {
            return periodEnd > now
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.isDate(entry.fetchedAt, equalTo: now, toGranularity: .month)
    }

    /// Absolute, so the message — and the CloudKit status hash built from it —
    /// stays the same on every fetch that falls back to the same reading.
    private static func readingStamp(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    /// Builds the API and Vibe meters, choosing the best source per meter:
    /// web subscription page, then Admin API split, then the manual anchor or
    /// local estimate. Each meter falls back independently so a partial web
    /// parse (one meter missing) cannot suppress the other meter's fallback.
    static func assembleMeters(
        webResult: MistralWebSubscriptionResult?,
        admin: MistralAdminUsageResult?,
        local: MistralLocalUsageSummary?,
        fields: [String: String],
        fallbackManualAllowance: Double? = nil,
        budgetUSD: Double? = nil,
        now: Date,
        account: ProviderAccountKey = .primary(.mistral),
        staleWebReadingNote: String? = nil,
        watermarkDefaults: UserDefaults? = nil
    ) -> MeterAssembly {
        let rawManualVibeAllowance = positiveDouble(fields[SpendProviderCredentialField.manualAllowance])
            ?? fallbackManualAllowance
        let rawManualVibeSpend = nonnegativeDouble(fields[SpendProviderCredentialField.manualSpent])
        let rawManualApiSpend = nonnegativeDouble(fields[SpendProviderCredentialField.mistralApiSpent])
        let rawManualApiAllowance = positiveDouble(fields[SpendProviderCredentialField.mistralApiAllowance])
        let manualCurrency = normalizedCurrency(fields[SpendProviderCredentialField.manualCurrency])
        let manualReset = ProviderDateParser.parse(fields[SpendProviderCredentialField.manualResetAt])
        let planName = fields[SpendProviderCredentialField.manualPlanName]

        let manualVibeAllowance = MistralVibeBudgetResolver.effectiveAllowance(
            rawAllowance: rawManualVibeAllowance,
            currency: manualCurrency,
            planName: planName,
            configuredBudgetUSD: budgetUSD
        )
        let manualApiAllowance = MistralVibeBudgetResolver.defaultApiAllowance(
            rawAllowance: rawManualApiAllowance,
            currency: manualCurrency,
            planName: planName
        )
        let discardedLegacyAnchor = MistralVibeBudgetResolver.shouldDiscardLegacyAnchor(
            rawAllowance: rawManualVibeAllowance,
            rawSpent: rawManualVibeSpend,
            currency: manualCurrency,
            planName: planName
        )
        let manualVibeSpend = discardedLegacyAnchor ? nil : rawManualVibeSpend

        var windows: [QuotaWindow] = []
        var signals: [QuotaSignal] = []

        // The Admin API only splits into two meters when it itemizes Vibe
        // spend. Its opaque-but-complete total still beats manual estimates,
        // but only when no web reading exists at all.
        let useAdminCombinedTotal = webResult == nil
            && admin?.vibeSpend == nil
            && admin?.totalSpendIsComplete == true

        if useAdminCombinedTotal, let admin {
            let adminVibeAllowance = manualVibeAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? (admin.currency == "USD" ? budgetUSD : nil)
            windows.append(
                QuotaWindow(
                    label: "Mistral usage this billing period",
                    windowKind: .monthly,
                    used: admin.totalSpend,
                    total: adminVibeAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Official Mistral Admin API total"
                )
            )
            return MeterAssembly(windows: windows, signals: signals, planName: planName)
        }

        // API meter: web page, then Admin API split, then manual anchor.
        if let webResult, let apiSpent = webResult.apiSpent {
            let apiAllowance = webResult.apiAllowance
                ?? manualApiAllowance
                ?? MistralVibeBudgetResolver.defaultApiAllowance(rawAllowance: nil, currency: webResult.currency, planName: webResult.planName ?? planName)
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: apiSpent,
                    total: apiAllowance,
                    resetDate: webResult.periodEnd ?? manualReset,
                    unit: webResult.currency,
                    subtitle: staleWebReadingNote ?? "Available via the API and Studio"
                )
            )
        } else if let admin, let vibeSpend = admin.vibeSpend {
            let adminApiAllowance = manualApiAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? MistralVibeBudgetResolver.defaultApiAllowance(rawAllowance: nil, currency: admin.currency, planName: planName)
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: max(0, admin.totalSpend - vibeSpend),
                    total: adminApiAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Available via the API and Studio"
                )
            )
        } else if let apiSpend = rawManualApiSpend {
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: apiSpend,
                    total: manualApiAllowance,
                    resetDate: manualReset,
                    unit: manualCurrency,
                    subtitle: "Available via the API and Studio"
                )
            )
        }

        // Vibe meter: web page, then Admin API split, then the manual anchor
        // advanced by the local watermark, then the pure local estimate.
        if let webResult, let vibeSpent = webResult.vibeSpent {
            let vibeAllowance = webResult.vibeAllowance
                ?? manualVibeAllowance
                ?? MistralVibeBudgetResolver.effectiveAllowance(rawAllowance: nil, currency: webResult.currency, planName: webResult.planName ?? planName, configuredBudgetUSD: budgetUSD)
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: vibeSpent,
                    total: vibeAllowance,
                    resetDate: webResult.periodEnd ?? manualReset,
                    unit: webResult.currency,
                    subtitle: staleWebReadingNote ?? "Vibe Code includes extra monthly usage"
                )
            )
        } else if let admin, let vibeSpend = admin.vibeSpend {
            let adminVibeAllowance = manualVibeAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? (admin.currency == "USD" ? budgetUSD : nil)
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: vibeSpend,
                    total: adminVibeAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Vibe Code includes extra monthly usage"
                )
            )
        } else if let manualSpend = manualVibeSpend {
            if let manualReset, manualReset <= now {
                signals.append(
                    QuotaSignal(
                        kind: .scheduledReset,
                        title: "Billing anchor expired",
                        message: "Update the Mistral Vibe Code reading for the new billing cycle.",
                        severity: .info,
                        confidence: 1,
                        windowLabel: "Vibe Code usage",
                        detectedAt: now
                    )
                )
            } else {
                let baseSignature = fields[SpendProviderCredentialField.anchorUpdatedAt]
                    ?? "\(manualSpend)|\(rawManualVibeAllowance ?? 0)|\(manualReset?.timeIntervalSince1970 ?? 0)"
                // Doctrine version forces a watermark rebase when local cost math changes.
                let signature = "\(MistralVibeUsageReader.estimateDoctrineVersion)|\(baseSignature)"
                let anchorUpdatedAt = ProviderDateParser.parse(
                    fields[SpendProviderCredentialField.anchorUpdatedAt]
                )
                let adjustment = MistralAnchorWatermarkStore.adjustment(
                    anchoredSpend: manualSpend,
                    currentLocalSpendUSD: local?.currentMonthCostUSD,
                    currency: manualCurrency,
                    signature: signature,
                    initialLocalIncrementUSD: anchorUpdatedAt.map {
                        local?.costUSD(since: $0) ?? 0
                    } ?? 0,
                    now: now,
                    account: account,
                    defaults: watermarkDefaults
                )
                windows.append(
                    QuotaWindow(
                        label: "Vibe Code usage",
                        windowKind: .monthly,
                        used: adjustment.spend,
                        total: manualVibeAllowance,
                        resetDate: manualReset,
                        unit: manualCurrency,
                        subtitle: adjustment.localIncrement > 0
                            ? "Manual Vibe reading plus TaskWraith-style local estimate"
                            : "Vibe Code includes extra monthly usage"
                    )
                )
            }
        } else if let local {
            let localCurrency = manualCurrency
            let localSpend = MistralVibeBudgetResolver.amountInCurrency(
                local.currentMonthCostUSD,
                currency: localCurrency
            ) ?? local.currentMonthCostUSD
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: localSpend,
                    total: manualVibeAllowance,
                    resetDate: manualReset,
                    unit: localCurrency,
                    subtitle: discardedLegacyAnchor
                        ? "TaskWraith-style local estimate; legacy shared-pool anchor ignored"
                        : "TaskWraith-style local estimate"
                )
            )
        }

        return MeterAssembly(
            windows: windows,
            signals: signals,
            planName: webResult?.planName ?? planName
        )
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








