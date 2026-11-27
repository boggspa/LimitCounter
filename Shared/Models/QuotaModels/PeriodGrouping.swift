import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Period Grouping

/// The buckets the "Period" compact layout stacks meters into.
///
/// Providers name the same reset cadence a dozen different ways —
/// Claude calls its five-hour window "Session", Ollama "Session usage",
/// Meta "Current usage", Kimi just "5H" — so the grouping keys off the
/// window label first and falls back to `QuotaWindowKind` only when the
/// label carries no period word.
public enum QuotaPeriodGroup: String, Codable, CaseIterable, Identifiable, Hashable {
    case fiveHour
    case daily
    case weekly
    case monthlyAndAPI

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fiveHour: return "5H"
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        case .monthlyAndAPI: return "Monthly + API"
        }
    }
}

public extension QuotaWindow {
    /// An identity for this meter that survives a refresh.
    ///
    /// `id` is a fresh `UUID` every time a provider is read, so it cannot carry
    /// anything the user chose — a dragged rank would reset on the next sync,
    /// and a `ForEach` keyed on it rebuilds every row on every refresh. Label,
    /// window kind and unit are what actually distinguish one meter from
    /// another, which is the same triple `QuotaResetDetector.WindowKey` keys its
    /// ledger on; the provider goes in front so two providers' identically
    /// named meters stay distinct when they share a list.
    ///
    /// This assumes one meter per provider per triple, which is the same
    /// assumption `WindowKey` has always made. A provider that emitted two
    /// windows identical in all three would collapse to one identity here, in
    /// the reset ledger, and in `ForEach` — none of the shipping providers does,
    /// and the two Claude weekly windows differ by unit.
    ///
    /// `nonisolated` because the app target builds with
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` while the callers — the
    /// meter-order store's `key(providerID:window:)`, the widget target and the
    /// standalone test harnesses — are not main-actor isolated. It only reads
    /// `let` fields, so there is nothing to isolate.
    nonisolated func stableIdentity(for providerID: ProviderID) -> String {
        [
            providerID.rawValue,
            label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            windowKind.rawValue,
            unit.lowercased()
        ].joined(separator: "|")
    }

    /// Which period bucket this meter belongs in.
    ///
    /// `providerID` only matters for windows whose kind is `.custom`:
    /// Gemini CLI models its per-model free-tier caps that way even
    /// though they reset daily, while the spend providers (DeepSeek,
    /// Cerebras) use `.custom` for rolling credit balances.
    func periodGroup(for providerID: ProviderID? = nil) -> QuotaPeriodGroup {
        let descriptor = label.lowercased()

        if descriptor.contains("5h") || descriptor.contains("5-hour") || descriptor.contains("5 hour") {
            return .fiveHour
        }
        if descriptor.contains("7d") || descriptor.contains("7-day") || descriptor.contains("7 day")
            || descriptor.contains("week") {
            return .weekly
        }
        if descriptor.contains("24h") || descriptor.contains("24-hour") || descriptor.contains("daily") {
            return .daily
        }
        if descriptor.contains("30d") || descriptor.contains("monthly") || descriptor.contains("month") {
            return .monthlyAndAPI
        }

        switch windowKind {
        case .session:
            return .fiveHour
        case .daily:
            return .daily
        case .weekly:
            return .weekly
        case .monthly, .yearly, .sliding, .project:
            return .monthlyAndAPI
        case .custom:
            return providerID == .gemini ? .daily : .monthlyAndAPI
        }
    }
}

/// One meter row in the period layout. `window` is nil for a provider
/// that has no meters yet — it still gets a row so the user can see the
/// provider is connected but idle (OpenRouter, a freshly added key).
public struct QuotaPeriodRow: Identifiable, Equatable, Hashable {
    /// Stable across refreshes, unlike the window's own `id`. A `ForEach`
    /// keyed on a fresh UUID rebuilds every row whenever a provider refreshes,
    /// which is invisible until something is being dragged — then it cancels.
    public let id: String
    public let providerID: ProviderID
    /// Which account of the provider the row belongs to; empty for the primary.
    public let accountSlot: String
    public let label: String
    public let window: QuotaWindow?

    public init(
        id: String,
        providerID: ProviderID,
        accountSlot: String = ProviderAccountKey.primarySlot,
        label: String,
        window: QuotaWindow?
    ) {
        self.id = id
        self.providerID = providerID
        self.accountSlot = accountSlot
        self.label = label
        self.window = window
    }

    public var accountKey: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: accountSlot)
    }
}

public struct QuotaPeriodSection: Identifiable, Equatable, Hashable {
    public let group: QuotaPeriodGroup
    public let rows: [QuotaPeriodRow]

    public var id: String { group.rawValue }

    public init(group: QuotaPeriodGroup, rows: [QuotaPeriodRow]) {
        self.group = group
        self.rows = rows
    }

    /// Regroups already-ordered snapshots by reset period.
    ///
    /// Snapshots arrive in dashboard order, so within a period the rows
    /// keep the provider order the user dragged into place, and within a
    /// provider they keep the order the client emitted the windows in.
    /// Empty sections are dropped; providers with no meters land at the
    /// bottom of the last section.
    public static func sections(from snapshots: [QuotaSnapshot]) -> [QuotaPeriodSection] {
        var rowsByGroup: [QuotaPeriodGroup: [QuotaPeriodRow]] = [:]
        var idleRows: [QuotaPeriodRow] = []

        for snapshot in snapshots {
            let windows = snapshot.summaryWindows
            // Row ids are per account so two accounts of one provider never
            // collapse into one row; the primary account's ids are unchanged.
            let accountPrefix = snapshot.isPrimaryAccount ? "" : "\(snapshot.accountKey.rawValue)|"
            guard !windows.isEmpty else {
                // A balance-only account is represented in Usage Credits.
                guard snapshot.usageCredits == nil, snapshot.availableResets == nil else { continue }
                idleRows.append(
                    QuotaPeriodRow(
                        id: "idle|\(snapshot.accountKey.rawValue)",
                        providerID: snapshot.providerID,
                        accountSlot: snapshot.accountSlot,
                        label: snapshot.accountDisplayName,
                        window: nil
                    )
                )
                continue
            }

            for window in windows {
                let row = QuotaPeriodRow(
                    id: accountPrefix + window.stableIdentity(for: snapshot.providerID),
                    providerID: snapshot.providerID,
                    accountSlot: snapshot.accountSlot,
                    label: snapshot.periodRowLabel(for: window),
                    window: window
                )
                rowsByGroup[window.periodGroup(for: snapshot.providerID), default: []].append(row)
            }
        }

        var sections = QuotaPeriodGroup.allCases.compactMap { group -> QuotaPeriodSection? in
            guard let rows = rowsByGroup[group], !rows.isEmpty else { return nil }
            return QuotaPeriodSection(group: group, rows: rows)
        }

        guard !idleRows.isEmpty else { return sections }

        if let last = sections.indices.last {
            sections[last] = QuotaPeriodSection(
                group: sections[last].group,
                rows: sections[last].rows + idleRows
            )
        } else {
            sections = [QuotaPeriodSection(group: .monthlyAndAPI, rows: idleRows)]
        }
        return sections
    }
}

public extension QuotaSnapshot {
    /// Row label for the period layout, which has no per-provider header
    /// to lean on: the provider name is prefixed to the window label,
    /// with any overlap between the two collapsed so "MiMo Token Plan" +
    /// "Plan Quota" reads "MiMo Token Plan Quota" rather than repeating
    /// "Plan".
    func periodRowLabel(for window: QuotaWindow) -> String {
        let displayName = accountDisplayName
        let providerWords = displayName.split(separator: " ").map(String.init)
        let labelWords = window.label.split(separator: " ").map(String.init)

        guard !labelWords.isEmpty else { return displayName }
        guard !providerWords.isEmpty else { return window.label }

        func lowered(_ words: [String]) -> [String] { words.map { $0.lowercased() } }

        var overlap = 0
        for count in stride(from: min(providerWords.count, labelWords.count), through: 1, by: -1)
        where lowered(Array(providerWords.suffix(count))) == lowered(Array(labelWords.prefix(count))) {
            overlap = count
            break
        }

        return (providerWords + labelWords.dropFirst(overlap)).joined(separator: " ")
    }
}

