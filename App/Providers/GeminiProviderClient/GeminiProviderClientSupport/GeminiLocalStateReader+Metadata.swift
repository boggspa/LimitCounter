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
    func loadMetadata(rootURL: URL) -> GeminiMetadata {
        var metadata = GeminiMetadata()

        let accountsURL = rootURL.appendingPathComponent("google_accounts.json")
        if let data = try? Data(contentsOf: accountsURL),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            metadata.activeEmail = json["active"] as? String
        }

        let settingsURL = rootURL.appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            // Read auth type
            if let security = json["security"] as? [String: Any],
               let auth = security["auth"] as? [String: Any] {
                metadata.authType = auth["selectedType"] as? String
            }
            // Read default model
            if let model = json["model"] as? [String: Any],
               let modelName = model["name"] as? String {
                metadata.defaultModel = modelName
            }
        }

        return metadata
    }
    func findMostRecentModel(before timestamp: Date, in timeline: [(timestamp: Date, model: String)]) -> String? {
        timeline
            .filter { $0.timestamp <= timestamp }
            .max { $0.timestamp < $1.timestamp }?
            .model
    }
    func recordRequest(
        at timestamp: Date,
        modelName: String,
        dayStart: Date,
        weekStart: Date,
        modelQuotas: inout [String: ModelQuotaInfo],
        totalRequests: inout Double,
        dailyRequests: inout Double,
        weeklyRequests: inout Double,
        oldestDailyRequestAt: inout Date?,
        oldestWeeklyRequestAt: inout Date?
    ) {
        totalRequests += 1

        guard timestamp >= weekStart || modelQuotas[modelName] != nil else {
            return
        }

        var info = modelQuotas[modelName] ?? ModelQuotaInfo(modelName: modelName)
        if timestamp >= dayStart {
            dailyRequests += 1
            info.dailyRequests += 1
            if let existing = info.oldestDailyRequestAt {
                info.oldestDailyRequestAt = min(existing, timestamp)
            } else {
                info.oldestDailyRequestAt = timestamp
            }
            if let existing = oldestDailyRequestAt {
                oldestDailyRequestAt = min(existing, timestamp)
            } else {
                oldestDailyRequestAt = timestamp
            }
        }
        if timestamp >= weekStart {
            weeklyRequests += 1
            info.weeklyRequests += 1
            if let existing = info.oldestWeeklyRequestAt {
                info.oldestWeeklyRequestAt = min(existing, timestamp)
            } else {
                info.oldestWeeklyRequestAt = timestamp
            }
            if let existing = oldestWeeklyRequestAt {
                oldestWeeklyRequestAt = min(existing, timestamp)
            } else {
                oldestWeeklyRequestAt = timestamp
            }
        }
        modelQuotas[modelName] = info
    }
    func rollingResetDate(from oldestRequestAt: Date?, duration: TimeInterval) -> Date? {
        guard let oldestRequestAt else { return nil }
        return oldestRequestAt.addingTimeInterval(duration)
    }
    func resolvedGeminiLimitPreset(from credentials: ProviderCredential?) -> GeminiLimitPreset {
        guard let rawValue = credentials?.extraFields?[GeminiLimitPreset.storageKey],
              let preset = GeminiLimitPreset(rawValue: rawValue) else {
            return .automatic
        }
        return preset
    }
    func resolvedGeminiLimitProfile(
        for preset: GeminiLimitPreset,
        authType: String?,
        activeEmail: String?
    ) -> GeminiLimitProfile {
        switch preset {
        case .automatic:
            switch authType {
            case "vertex-express":
                return .highThroughput
            case "api-key":
                return .conservative
            case "oauth-personal", "oauth":
                return isLikelyWorkspaceEmail(activeEmail) ? .highThroughput : .standard
            default:
                return .standard
            }
        case .conservative:
            return .conservative
        case .standard:
            return .standard
        case .highThroughput:
            return .highThroughput
        }
    }
    func isLikelyWorkspaceEmail(_ email: String?) -> Bool {
        guard let email else { return false }
        let emailLower = email.lowercased()

        // Consumer email domains (definitely not workspace)
        let consumerDomains = [
            "gmail.com", "googlemail.com",
            "hotmail.com", "hotmail.co.uk", "live.com", "outlook.com", "msn.com",
            "yahoo.com", "yahoo.co.uk", "yahoo.co.in",
            "aol.com", "icloud.com", "me.com", "mac.com",
            "protonmail.com", "proton.me",
            "mail.com", "gmx.com", "gmx.net"
        ]

        // Check if it's a consumer domain
        for domain in consumerDomains {
            if emailLower.hasSuffix("@\(domain)") {
                return false
            }
        }

        // Positive detection for enterprise/education domains
        // .edu, .org, .gov, .mil are almost always institutional
        let institutionalTLDs = ["edu", "org", "gov", "mil"]
        for tld in institutionalTLDs {
            if emailLower.hasSuffix(".\(tld)") {
                return true
            }
        }

        // Company domains (non-consumer, non-institutional) are likely workspace
        // This is a reasonable default heuristic
        return true
    }
}
