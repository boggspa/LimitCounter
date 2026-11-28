import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - BrowserMeterRefreshStore

/// Caches parsed readings, never browser HTML or cookies. The in-flight task
/// belongs to the store so overlapping refreshes share one browser navigation.
@MainActor
final class BrowserMeterRefreshStore {
    static let shared = BrowserMeterRefreshStore()
    private nonisolated struct Entry: Codable, Sendable {
        var value: Data?
        var fetchedAt: Date?
        var nextAttemptAt: Date
        var failure: String?
        /// Optional so entries cached before the kind was recorded still decode.
        var failureIsCredential: Bool?
    }
    private let defaults: UserDefaults
    private var inFlight: [String: Task<Entry, Never>] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: "group.com.chrisizatt.LLMUsageCounter") ?? .standard
    }

    func read<Value: Codable & Sendable>(
        url: URL,
        sessionID: String,
        initial: Value?,
        initialAt: Date?,
        interval: TimeInterval,
        failureInterval: TimeInterval,
        now: Date = Date(),
        fetch: @escaping @MainActor () async throws -> Value
    ) async -> BrowserMeterResult<Value> {
        let key = BrowserSessionRefreshPolicy.cacheKey(url: url, sessionID: sessionID)
        func result(_ entry: Entry) -> BrowserMeterResult<Value> {
            BrowserMeterResult(
                value: entry.value.flatMap { try? JSONDecoder().decode(Value.self, from: $0) },
                fetchedAt: entry.fetchedAt,
                failure: entry.failure,
                failureIsCredential: entry.failureIsCredential ?? false
            )
        }
        if let task = inFlight[key] { return result(await task.value) }
        var entry = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
            ?? Entry(value: nil, fetchedAt: nil, nextAttemptAt: .distantPast, failure: nil, failureIsCredential: nil)
        if let initial, let initialAt, initialAt > (entry.fetchedAt ?? .distantPast) {
            entry.value = try? JSONEncoder().encode(initial)
            entry.fetchedAt = initialAt
            entry.nextAttemptAt = max(entry.nextAttemptAt, initialAt.addingTimeInterval(interval))
        }
        if now < entry.nextAttemptAt { return result(entry) }

        entry.nextAttemptAt = now.addingTimeInterval(failureInterval)
        defaults.set(try? JSONEncoder().encode(entry), forKey: key)
        let previous = entry
        let task = Task { @MainActor in
            var next = previous
            do {
                let value = try await fetch()
                next.value = try JSONEncoder().encode(value)
                next.fetchedAt = now
                next.nextAttemptAt = now.addingTimeInterval(interval)
                next.failure = nil
                next.failureIsCredential = nil
            } catch {
                next.failure = error.localizedDescription
                next.failureIsCredential = (error as? ProviderFetchError)?.isCredentialFailure ?? false
            }
            defaults.set(try? JSONEncoder().encode(next), forKey: key)
            return next
        }
        inFlight[key] = task
        let completed = await task.value
        inFlight[key] = nil
        return result(completed)
    }
}

