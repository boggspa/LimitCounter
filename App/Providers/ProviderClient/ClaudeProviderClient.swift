import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude Provider Client

/// Source-aware cache for the Anthropic OAuth usage endpoint.
/// The endpoint is aggressively rate-limited (HTTP 429 after only a couple of
/// requests per minute), so we serve a recent successful response if the
/// dashboard refreshes faster than `freshTTL`, and we fall back to the most
/// recent successful response whenever the live call fails transiently.
///
/// OAuth quota and local transcript snapshots intentionally share the Claude
/// provider ID, so the general snapshot store cannot identify their source.
/// This cache persists quota-only snapshots under its own key and validates
/// every candidate before use. That prevents transcript token totals from
/// contaminating the last-known-good quota path.
final class ClaudeOAuthResponseCache: @unchecked Sendable {
    static let shared = ClaudeOAuthResponseCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "claude.oauthQuotaSnapshot.v1"

    private static let accountCachesLock = NSLock()
    nonisolated(unsafe) private static var accountCaches: [ProviderAccountKey: ClaudeOAuthResponseCache] = [:]

    /// One cache per account. The primary account keeps `shared` and its
    /// persistence key; a secondary account persists under a slot-suffixed key
    /// and only ever migrates legacy snapshots filed under its own slot.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeOAuthResponseCache {
        guard !account.isPrimary else { return shared }
        accountCachesLock.lock()
        defer { accountCachesLock.unlock() }
        if let existing = accountCaches[account] { return existing }
        let cache = ClaudeOAuthResponseCache(
            persistenceKey: "\(defaultPersistenceKey).\(account.slot)",
            legacySnapshotLoader: {
                QuotaSnapshotStore.shared.loadSnapshots()
                    .first { $0.accountKey == account && $0.fetchState == .success }
            }
        )
        accountCaches[account] = cache
        return cache
    }

    /// Serve cached snapshot without touching the network if newer than this.
    private let freshTTL: TimeInterval
    /// Serve in-memory stale snapshot on transient failure within this window.
    /// Beyond it we hop to the disk-persisted snapshot via QuotaSnapshotStore.
    private let staleTTL: TimeInterval
    /// Hard cap on how old a disk-persisted snapshot can be before we give
    /// up and let the error surface. 24h is generous enough to ride out
    /// extended Anthropic outages while still surfacing a problem when
    /// something is genuinely broken for the user (expired creds, deleted
    /// keychain entry, etc.).
    private let diskMaxAge: TimeInterval
    private let defaults: UserDefaults
    private let persistenceKey: String
    private let legacySnapshotLoader: () -> QuotaSnapshot?

    private let lock = NSLock()
    private var stored: (snapshot: QuotaSnapshot, fetchedAt: Date)?
    /// The identity behind the token last profiled, keyed by a hash of that
    /// token. Process-lifetime only: the fingerprint that matters across
    /// launches is the one on the stored snapshot.
    private var identity: (tokenHash: String, fingerprint: String)?
    /// The endpoint routing UUID stays in memory and is never written to shared snapshots.
    private var organization: (tokenHash: String, id: String)?

    init(
        freshTTL: TimeInterval = 120,                  // 2 min
        staleTTL: TimeInterval = 4 * 60 * 60,          // 4 hours
        diskMaxAge: TimeInterval = 24 * 60 * 60,       // 24 hours
        defaults: UserDefaults? = nil,
        persistenceKey: String = ClaudeOAuthResponseCache.defaultPersistenceKey,
        legacySnapshotLoader: @escaping () -> QuotaSnapshot? = {
            QuotaSnapshotStore.shared.loadSnapshots()
                .first { $0.providerID == .claude && $0.fetchState == .success }
        }
    ) {
        self.freshTTL = freshTTL
        self.staleTTL = staleTTL
        self.diskMaxAge = diskMaxAge
        self.defaults = defaults
            ?? UserDefaults(suiteName: Self.appGroupID)
            ?? .standard
        self.persistenceKey = persistenceKey
        self.legacySnapshotLoader = legacySnapshotLoader
    }

    func isBackingOff(now: Date = Date()) -> Bool {
        guard let retryAt = defaults.object(forKey: persistenceKey + ".retryAfter") as? Date else { return false }
        return retryAt > now
    }

    func deferRequests(retryAfter: String?, now: Date = Date()) {
        let seconds = retryAfter.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        let retryDate = retryAfter.flatMap { formatter.date(from: $0) }
        let delay = max(120, seconds ?? retryDate?.timeIntervalSince(now) ?? 300)
        defaults.set(now.addingTimeInterval(delay), forKey: persistenceKey + ".retryAfter")
    }

    func fresh(now: Date = Date()) -> QuotaSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, now.timeIntervalSince(stored.fetchedAt) < freshTTL else {
            return nil
        }
        return stored.snapshot
    }

    /// The fingerprint already established for this exact token, if any. A
    /// token the CLI rotated, or one from a `/login` to another account, has
    /// a different hash and profiles again.
    func cachedFingerprint(forToken token: String) -> String? {
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        guard let identity, identity.tokenHash == hash else { return nil }
        return identity.fingerprint
    }

    func storeFingerprint(_ fingerprint: String, forToken token: String) {
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        identity = (hash, fingerprint)
    }

    func cachedOrganizationID(forToken token: String) -> String? {
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        guard let organization, organization.tokenHash == hash else { return nil }
        return organization.id
    }

    func storeOrganizationID(_ organizationID: String, forToken token: String) {
        guard UUID(uuidString: organizationID) != nil else { return }
        let hash = Self.tokenHash(token)
        lock.lock(); defer { lock.unlock() }
        organization = (hash, organizationID)
    }

    private static func tokenHash(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Last-known-good snapshot to serve when the live fetch fails for a
    /// transient reason. Layered fallback:
    ///   1. In-memory: most recent successful response from this process.
    ///   2. Disk: dedicated OAuth quota snapshot, stripped of bulky events.
    ///   3. Legacy disk: a validated OAuth snapshot from QuotaSnapshotStore,
    ///      used only to migrate installs that predate the dedicated cache.
    func staleFallback(now: Date = Date()) -> QuotaSnapshot? {
        lock.lock()
        if let stored, now.timeIntervalSince(stored.fetchedAt) < staleTTL {
            let snapshot = stored.snapshot
            lock.unlock()
            return snapshot
        }
        lock.unlock()

        if let disk = loadPersistedSnapshot(),
           now.timeIntervalSince(disk.fetchedAt) < diskMaxAge {
            return disk
        }

        guard let legacy = legacySnapshotLoader(),
              Self.isOAuthQuotaSnapshot(legacy),
              now.timeIntervalSince(legacy.fetchedAt) < diskMaxAge else {
            return nil
        }

        persist(Self.quotaOnlySnapshot(from: legacy))
        return legacy
    }

    func store(_ snapshot: QuotaSnapshot, now: Date = Date()) {
        guard Self.isOAuthQuotaSnapshot(snapshot) else { return }

        lock.lock()
        stored = (snapshot, now)
        lock.unlock()

        persist(Self.quotaOnlySnapshot(from: snapshot))
    }

    static func isOAuthQuotaSnapshot(_ snapshot: QuotaSnapshot) -> Bool {
        snapshot.providerID == .claude
            && snapshot.fetchState == .success
            && snapshot.windows.contains { window in
                window.hasExplicitLimit
                    && window.unit.trimmingCharacters(in: .whitespacesAndNewlines) == "%"
            }
    }

    private func loadPersistedSnapshot() -> QuotaSnapshot? {
        guard let data = defaults.data(forKey: persistenceKey) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(QuotaSnapshot.self, from: data),
              Self.isOAuthQuotaSnapshot(snapshot) else {
            defaults.removeObject(forKey: persistenceKey)
            return nil
        }
        return snapshot
    }

    private func persist(_ snapshot: QuotaSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        defaults.set(data, forKey: persistenceKey)
    }

    private static func quotaOnlySnapshot(from snapshot: QuotaSnapshot) -> QuotaSnapshot {
        QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: snapshot.windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }
}

final class ClaudeTimeoutRaceState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    // Releasing this lock-protected state requires no actor hop. Explicit
    // isolation also avoids Swift 6.2's iOS Release optimizer crash in deinit.
    nonisolated deinit {}

    func resume(with value: Value) -> Bool {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return false
        }
        self.continuation = nil
        lock.unlock()

        continuation.resume(returning: value)
        return true
    }
}

actor ClaudeLocalEventScanCoordinator {
    static let shared = ClaudeLocalEventScanCoordinator()

    private static let instancesLock = NSLock()
    nonisolated(unsafe) private static var instances: [ProviderAccountKey: ClaudeLocalEventScanCoordinator] = [:]

    /// Each account scans its own config folder, so each keeps its own
    /// in-flight task and cached buckets.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeLocalEventScanCoordinator {
        guard !account.isPrimary else { return shared }
        instancesLock.lock()
        defer { instancesLock.unlock() }
        if let existing = instances[account] { return existing }
        let coordinator = ClaudeLocalEventScanCoordinator()
        instances[account] = coordinator
        return coordinator
    }

    private var activeTask: Task<[UsageEvent], Never>?
    private var cachedEvents: [UsageEvent] = []
    private var cachedAt: Date?

    func cachedEvents(maxAge: TimeInterval, now: Date = Date()) -> [UsageEvent]? {
        guard let cachedAt, now.timeIntervalSince(cachedAt) < maxAge else {
            return nil
        }
        return cachedEvents
    }

    func startIfIdle(_ operation: @escaping @Sendable () async -> [UsageEvent]) -> Task<[UsageEvent], Never>? {
        guard activeTask == nil else {
            return nil
        }

        let task = Task {
            await operation()
        }
        activeTask = task

        Task {
            let events = await task.value
            finish(events: events)
        }

        return task
    }

    private func finish(events: [UsageEvent]) {
        cachedEvents = events
        cachedAt = Date()
        activeTask = nil
    }
}

