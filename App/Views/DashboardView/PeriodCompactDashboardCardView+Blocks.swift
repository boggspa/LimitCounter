import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif

// MARK: - PeriodCompactDashboardCardView

/// Compact layout, "Period" style: the same stacked meter rows as
/// `CompactDashboardCardView`, but regrouped under the reset period they
/// belong to (5H / Daily / Weekly / Monthly + API) instead of under
/// their provider. Rows keep the provider accent on the bar, and name
/// their provider inline since there is no per-provider header.
extension PeriodCompactDashboardCardView {

    func readoutBlock(title: String, naturalRows: [CompactReadout], scope: String) -> some View {
        let rows = meterOrderStore.ordered(naturalRows, scope: scope, key: \.id)
        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .padding(.bottom, 1)

            ReorderableStack(
                items: rows,
                key: \.id,
                spacing: 6,
                accent: { Color(hex: $0.providerID.accentColorHex) },
                onMove: { key, gap in
                    meterOrderStore.move(key, toGap: gap, scope: scope, natural: naturalRows.map(\.id))
                },
                row: { readout, reorder in
                    CompactReadoutRow(readout: readout, showsProvider: true) {
                        ReorderGrip(key: readout.id, label: readout.label + " " + title, style: .lines, controller: reorder)
                    }
                },
                phantom: { readout in
                    ReorderPhantomRow {
                        CompactReadoutRow(readout: readout, showsProvider: true) { ReorderGripGlyph() }
                    }
                }
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCardBackground(accent: ProGlassTheme.accent, cornerRadius: 16)
    }
    @ViewBuilder
    func sectionBlock(_ section: QuotaPeriodSection) -> some View {
        let scope = MeterOrderStore.scopeForPeriod(section.group)
        // Keyed per account, as the rows' own ids are. A provider-only key
        // gave two accounts' "Weekly" rows one name, and the saved order then
        // showed the first account's row in both places.
        let naturalMeterRows = section.rows.filter { $0.window != nil }
        let meterKeys = naturalMeterRows.compactMap(MeterOrderStore.key(for:))
        let orderedMeterRows = meterOrderStore.ordered(
            naturalMeterRows,
            scope: scope,
            key: { MeterOrderStore.key(for: $0) ?? $0.id }
        )
        let idleRows = section.rows.filter { $0.window == nil }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(section.group.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 4)

                Text(section.rows.count == 1 ? "1 meter" : "\(section.rows.count) meters")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .padding(.bottom, 1)

            if !orderedMeterRows.isEmpty {
                ReorderableStack(
                    items: orderedMeterRows,
                    key: { MeterOrderStore.key(for: $0) ?? $0.id },
                    spacing: 6,
                    accent: { Color(hex: $0.providerID.accentColorHex) },
                    onMove: { key, gap in
                        meterOrderStore.move(key, toGap: gap, scope: scope, natural: meterKeys)
                    },
                    row: { row, meterReorder in
                        meterRow(row) {
                            ReorderGrip(
                                key: MeterOrderStore.key(for: row) ?? row.id,
                                label: row.label,
                                style: .lines,
                                controller: meterReorder
                            )
                        }
                    },
                    phantom: { row in
                        ReorderPhantomRow {
                            meterRow(row) { ReorderGripGlyph() }
                        }
                    }
                )
            }

            ForEach(idleRows) { row in
                meterRow(row) {
                    Color.clear.frame(width: ReorderGrip.lineSlot.width, height: ReorderGrip.lineSlot.height)
                }
            }
        }
    }
    @ViewBuilder
    func meterRow<Leading: View>(_ row: QuotaPeriodRow, @ViewBuilder leading: () -> Leading) -> some View {
        let accent = Color(hex: row.providerID.accentColorHex)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                leading()

                ProviderBrandIconView(providerID: row.providerID, size: 13)
                    .frame(width: 16, height: 16)

                Text(row.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 6)

                if let window = row.window {
                    if let resetDate = window.resetDate {
                        Text("Resets \(resetDate.absoluteResetString)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Text(compactMeterValueText(for: window, providerID: row.providerID))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(usageColor(for: window.fractionUsed, accentColor: accent))
                        .lineLimit(1)
                        .monospacedDigit()
                        .frame(minWidth: 38, alignment: .trailing)
                } else {
                    Text("No usage data yet")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            if let window = row.window, window.hasExplicitLimit {
                QuotaProgressBar(
                    fraction: window.fractionUsed,
                    accentColor: accent,
                    height: 4,
                    pace: window.pace(providerID: row.providerID),
                    segmentCount: window.segmentCount(for: row.providerID)
                )
            }
        }
    }
}


