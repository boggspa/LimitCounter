import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiLocalStateReader (extension)

extension GeminiLocalStateReader {
    func loadCachedSnapshot(latestFileDate: Date) -> QuotaSnapshot? {
        let defaults = UserDefaults.standard

        guard let cachedDate = defaults.object(forKey: Self.cacheDateKey) as? Date else {
            return nil
        }

        guard cachedDate == latestFileDate else {
            return nil
        }

        guard let data = defaults.data(forKey: Self.cacheKey) else {
            return nil
        }

        guard let cached = try? decoder.decode(QuotaSnapshot.self, from: data) else {
            return nil
        }

        return cached
    }
    func cacheSnapshot(_ snapshot: QuotaSnapshot, latestFileDate: Date) {
        let defaults = UserDefaults.standard
        guard let data = try? encoder().encode(snapshot) else {
            return
        }

        defaults.set(data, forKey: Self.cacheKey)
        defaults.set(latestFileDate, forKey: Self.cacheDateKey)
    }
    func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
