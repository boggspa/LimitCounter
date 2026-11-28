import WidgetKit
import SwiftUI
import AppIntents


#if os(iOS)
// MARK: - LockScreenMeterStackRow

public struct LockScreenMeterStackRow: Identifiable, Hashable {
    public let id: String
    public let providerID: ProviderID
    public let title: String
    public let valueText: String
    public let fraction: Double
    public let accentHex: String
    public let pace: QuotaPace?
    public let segmentCount: Int?
}


// MARK: - LockScreenMeterStackRowView

struct LockScreenMeterStackRowView: View {
    let row: LockScreenMeterStackRow
    var modeTag: String? = nil

    private var accent: Color {
        Color(hex: row.accentHex)
    }

    var body: some View {
        HStack(spacing: 4) {
            ProviderBrandIconView(providerID: row.providerID, size: 9)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 0.5) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(row.title)
                        .font(.system(size: 8.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    Spacer(minLength: 2)

                    if let modeTag {
                        Text(modeTag)
                            .font(.system(size: 7, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Text(row.valueText)
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(usageColor(for: row.fraction, accentColor: accent))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .monospacedDigit()
                        .widgetAccentable(true)
                }

                QuotaProgressBar(
                    fraction: row.fraction,
                    accentColor: accent,
                    height: 2.2,
                    pace: row.pace,
                    segmentCount: row.segmentCount
                )
                .widgetAccentable(true)
            }
        }
        .frame(height: 11.5)
    }
}


// MARK: - LockScreenMeterStackSelector

enum LockScreenMeterStackSelector {
    static func rows(
        from snapshots: [QuotaSnapshot],
        mode: LockScreenMeterMode,
        fillWithCodexSubmeters: Bool = true,
        at date: Date
    ) -> [LockScreenMeterStackRow] {
        let visible = filteredSnapshots(snapshots)
        var rows: [LockScreenMeterStackRow] = []
        var selectedWindowIDs = Set<UUID>()

        for snapshot in visible {
            guard let window = primaryWindow(for: snapshot, mode: mode) else { continue }
            rows.append(row(for: snapshot, window: window, mode: mode, date: date, isSupplementalCodex: false))
            selectedWindowIDs.insert(window.id)
        }

        if mode == .weekly, fillWithCodexSubmeters, rows.count < 6, let codex = visible.first(where: { $0.providerID == .openai }) {
            let supplemental = codex.windows
                .filter { !selectedWindowIDs.contains($0.id) && isWeeklyWindow($0) }
                .prefix(6 - rows.count)

            for window in supplemental {
                rows.append(row(for: codex, window: window, mode: mode, date: date, isSupplementalCodex: true))
            }
        }

        return rows
    }

    private static func filteredSnapshots(_ snapshots: [QuotaSnapshot]) -> [QuotaSnapshot] {
        let defaults = UserDefaults(suiteName: "group.com.chrisizatt.LLMUsageCounter") ?? .standard
        let stored = defaults.array(forKey: "hiddenProviderIDs") as? [String] ?? []
        let hidden = Set(stored.compactMap(ProviderID.init(rawValue:)))

        return snapshots
            .filter { snapshot in
                snapshot.providerID.isUserFacingInProviderLists
                    && snapshot.providerID != .chatgpt
                    && snapshot.providerID != .cursor
                    && !hidden.contains(snapshot.providerID)
                    && snapshot.fetchState != .notConfigured
            }
            .sorted {
                ProviderCardOrderStore.nonisolatedRank(for: $0.providerID) < ProviderCardOrderStore.nonisolatedRank(for: $1.providerID)
            }
    }

    private static func primaryWindow(for snapshot: QuotaSnapshot, mode: LockScreenMeterMode) -> QuotaWindow? {
        switch mode {
        case .session5h:
            if let exact = snapshot.windows.first(where: isFiveHourWindow) {
                return exact
            }

            if snapshot.providerID == .gemini {
                return snapshot.summaryWindows.first
            }

            if snapshot.providerID == .devin {
                return snapshot.windows.first(where: { $0.windowKind == .daily || normalized($0.label).contains("daily") })
                    ?? snapshot.summaryWindows.first
            }

            return nil

        case .weekly:
            return snapshot.windows.first(where: isWeeklyWindow)
        }
    }

    private static func row(
        for snapshot: QuotaSnapshot,
        window: QuotaWindow,
        mode: LockScreenMeterMode,
        date: Date,
        isSupplementalCodex: Bool
    ) -> LockScreenMeterStackRow {
        let title = compactTitle(for: snapshot, window: window, mode: mode, isSupplementalCodex: isSupplementalCodex)
        return LockScreenMeterStackRow(
            id: "\(snapshot.accountKey.rawValue)-\(window.id.uuidString)",
            providerID: snapshot.providerID,
            title: title,
            valueText: window.leadingValueText,
            fraction: window.fractionUsed,
            accentHex: snapshot.providerID.accentColorHex,
            pace: window.pace(providerID: snapshot.providerID, at: date),
            segmentCount: window.segmentCount(for: snapshot.providerID)
        )
    }

    private static func compactTitle(
        for snapshot: QuotaSnapshot,
        window: QuotaWindow,
        mode: LockScreenMeterMode,
        isSupplementalCodex: Bool
    ) -> String {
        guard isSupplementalCodex else {
            if snapshot.providerID == .gemini, snapshot.isPrimaryAccount {
                return "Gemini CLI"
            }
            return snapshot.accountDisplayName
        }

        var label = window.label
        label = label.replacingOccurrences(of: "GPT-5.3-Codex-Spark", with: "Spark")
        label = label.replacingOccurrences(of: "Codex", with: "")
        label = label.replacingOccurrences(of: "Weekly", with: "")
        label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountTitle = snapshot.accountBadgeText.map { "Codex · \($0)" } ?? "Codex"
        return label.isEmpty ? "\(accountTitle) Extra" : "\(accountTitle) \(label)"
    }

    private static func isFiveHourWindow(_ window: QuotaWindow) -> Bool {
        let descriptor = normalized("\(window.label) \(window.subtitle ?? "")")
        return descriptor.contains("5h")
            || descriptor.contains("5-hour")
            || descriptor.contains("5 hour")
            || (window.windowKind == .session && descriptor.contains("session"))
            || (window.windowKind == .sliding && descriptor.contains("5"))
    }

    private static func isWeeklyWindow(_ window: QuotaWindow) -> Bool {
        let descriptor = normalized("\(window.label) \(window.subtitle ?? "")")
        return window.windowKind == .weekly
            || descriptor.contains("weekly")
            || descriptor.contains("7d")
            || descriptor.contains("7-day")
            || descriptor.contains("7 day")
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

#endif
