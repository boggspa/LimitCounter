import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account
// MARK: - Gemini Code Assist Live Quota
//
// Replaces the prior heuristic (counting local history files) with the same
// authoritative source that `gemini /model` shows in the terminal: Google's
// internal Code Assist endpoint, called by the CLI as `retrieveUserQuota`.
// The response includes one bucket per model with a real `remainingFraction`.
//
// Endpoint:  POST https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota
// Body:      {"project": "default"}
// Auth:      Authorization: Bearer <google_oauth_access_token>
// Identifiers and refresh endpoint extracted from the shipped Gemini CLI bundle.







enum GeminiLiveQuotaFetcher {
    /// Calls the Code Assist quota endpoint and returns one `QuotaWindow` per
    /// bucket. Returns nil on auth/network failure (caller falls back to the
    /// local heuristic).
    static func fetchWindows(accessToken: String) async -> [QuotaWindow]? {
        if let cached = GeminiQuotaCache.shared.fresh() {
            return cached
        }
        let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["project": "default"])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                print("[GeminiLiveQuota] HTTP \(status) — falling back to stale cache if any")
                return GeminiQuotaCache.shared.staleFallback()
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = ISO8601Timestamp.decodingStrategy
            let parsed = try decoder.decode(GeminiQuotaResponse.self, from: data)

            let windows = buildWindows(from: parsed.buckets)
            GeminiQuotaCache.shared.store(windows)
            return windows
        } catch {
            print("[GeminiLiveQuota] Fetch error: \(error.localizedDescription)")
            return GeminiQuotaCache.shared.staleFallback()
        }
    }

    /// Maps each bucket into a `QuotaWindow`. Order matches what Gemini CLI
    /// shows: current-generation Pro / Flash / Flash Lite first, previews last;
    /// most-used at the top of each tier.
    private static func buildWindows(from buckets: [GeminiQuotaBucket]) -> [QuotaWindow] {
        // Sort: highest "used" first within priority tiers.
        let sorted = buckets.sorted { a, b in
            let aUsed = 1.0 - (a.remainingFraction ?? 1.0)
            let bUsed = 1.0 - (b.remainingFraction ?? 1.0)
            if (priority(a.modelId) != priority(b.modelId)) {
                return priority(a.modelId) < priority(b.modelId)
            }
            return aUsed > bUsed
        }

        return sorted.compactMap { bucket -> QuotaWindow? in
            guard let remaining = bucket.remainingFraction else { return nil }
            let usedPercent = max(0.0, min(100.0, (1.0 - remaining) * 100.0))
            return QuotaWindow(
                label: displayName(for: bucket.modelId),
                windowKind: .daily,
                used: usedPercent,
                total: 100,
                resetDate: bucket.resetTime,
                unit: "%",
                subtitle: "Live from Code Assist: \(bucket.modelId)"
            )
        }
    }

    /// Lower number = shown earlier. Groups by family then generation.
    private static func priority(_ modelId: String) -> Int {
        let id = modelId.lowercased()
        // Newest generation first.
        let genWeight = id.contains("3.1") ? 0 :
                        id.contains("3-") || id.hasSuffix("-3") ? 10 :
                        id.contains("2.5") ? 20 : 30
        let famWeight = id.contains("flash-lite") ? 2 :
                        id.contains("flash")      ? 1 :
                        id.contains("pro")        ? 0 : 3
        return genWeight + famWeight
    }

    /// Friendly label like "Pro 3.1 (preview)" or "Flash 2.5".
    private static func displayName(for modelId: String) -> String {
        let id = modelId.lowercased()
        let family: String =
            id.contains("flash-lite") ? "Flash Lite" :
            id.contains("flash")      ? "Flash" :
            id.contains("pro")        ? "Pro" : modelId
        let generation: String =
            id.contains("3.1") ? "3.1" :
            id.contains("3-")  || id.hasSuffix("-3") ? "3" :
            id.contains("2.5") ? "2.5" : ""
        let isPreview = id.contains("preview")
        let parts = [family, generation].filter { !$0.isEmpty }
        let base = parts.joined(separator: " ")
        return isPreview ? "\(base) (preview)" : base
    }
}
