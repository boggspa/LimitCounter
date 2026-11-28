import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Codex banked reset credits

/// Parses the two endpoints behind the Codex app's "Usage limit resets"
/// panel.
///
/// `GET /wham/rate-limit-reset-credits` lists the credits themselves
/// (`{credits: [{id, reset_type, status, granted_at, expires_at, title,
/// description}], available_count, total_earned_count, ...}`) and
/// `GET /wham/rate-limit-reset-credits/history` the granted/used events
/// (`{events: [{id, kind, occurred_at}], window_start, as_of, next_cursor}`)
/// for the last thirty days. Both are read with `JSONSerialization` so an
/// extra or renamed field never blanks the meter.
nonisolated enum CodexResetCreditsParser {
    struct Details: Equatable {
        let credits: [QuotaResetCredit]
        let availableCount: Int
        let earnedCount: Int?
    }

    static func parseDetails(_ data: Data) throws -> Details {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Codex reset credits were not a JSON object.")
        }
        let credits = (root["credits"] as? [[String: Any]] ?? []).compactMap { item -> QuotaResetCredit? in
            guard let id = string(item["id"] ?? item["credit_id"]) else { return nil }
            return QuotaResetCredit(
                id: id,
                status: string(item["status"]),
                grantedAt: parseDate(string(item["granted_at"] ?? item["created_at"])),
                expiresAt: parseDate(string(item["expires_at"])),
                title: string(item["title"]),
                note: string(item["description"]) ?? string(item["reset_type"])
            )
        }
        let availableCount = integer(root["available_count"])
            ?? credits.filter(\.isAvailable).count
        return Details(
            credits: credits,
            availableCount: availableCount,
            earnedCount: integer(root["total_earned_count"])
        )
    }

    static func parseHistory(_ data: Data) throws -> [QuotaResetCreditEvent] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Codex reset history was not a JSON object.")
        }
        let events = (root["events"] as? [[String: Any]] ?? []).compactMap { item -> QuotaResetCreditEvent? in
            guard let id = string(item["id"]),
                  let rawKind = string(item["kind"])?.lowercased(),
                  let occurredAt = parseDate(string(item["occurred_at"])) else {
                return nil
            }
            let kind: QuotaResetCreditEventKind
            switch rawKind {
            case "granted", "received", "earned":
                kind = .granted
            case "used", "redeemed", "consumed":
                kind = .used
            case "expired":
                kind = .expired
            default:
                return nil
            }
            return QuotaResetCreditEvent(id: id, kind: kind, occurredAt: occurredAt)
        }
        return events.sorted { $0.occurredAt > $1.occurredAt }
    }

    static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds > 1_000_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}





struct CodexCredits: Decodable {
    let balance: Double?

    enum CodingKeys: String, CodingKey {
        case balance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let numericBalance = try? container.decodeIfPresent(Double.self, forKey: .balance) {
            balance = numericBalance
        } else if let stringBalance = try? container.decodeIfPresent(String.self, forKey: .balance) {
            balance = Double(stringBalance)
        } else {
            balance = nil
        }
    }
}

