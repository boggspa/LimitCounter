import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - CompactDashboardCardView

/// Single-card dashboard view that stacks every visible provider's
/// meters back-to-back. Each provider gets a small header (logo +
/// name) followed by one row per meter:
///
/// ```
/// Label                 Resets DD/MM HH:MM                XX%
/// [============== progress bar ==============]
/// ```
///
/// The reset countdown is shown as an absolute timestamp via
/// `Date.absoluteResetString` to keep the row to a single line — the
/// rolling "in 2h 44m" phrasing would re-flow as numbers wobble.
struct CompactDashboardCardView: View {
    let snapshots: [QuotaSnapshot]
    let orderStore: ProviderCardOrderStore
    @ObservedObject private var meterOrderStore = MeterOrderStore.shared

    var body: some View {
        // Each account's block is dragged by the grip in its header; its
        // meters by theirs, within the block.
        ReorderableStack(
            items: snapshots,
            key: { $0.accountKey.rawValue },
            spacing: 14,
            accent: { Color(hex: $0.providerID.accentColorHex) },
            onMove: { key, gap in
                guard let account = ProviderAccountKey(rawValue: key) else { return }
                orderStore.move(account, toGap: gap, among: snapshots.map(\.accountKey))
            },
            row: { snapshot, blockReorder in
                VStack(alignment: .leading, spacing: 14) {
                    providerBlock(snapshot, blockReorder: blockReorder)
                    if snapshot.accountKey != snapshots.last?.accountKey {
                        Divider().overlay(Color.white.opacity(0.08))
                    }
                }
            },
            phantom: { snapshot in
                ReorderPhantomChip(providerID: snapshot.providerID, title: snapshot.accountDisplayName)
            }
        )
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCardBackground(accent: ProGlassTheme.accent, cornerRadius: 16)
    }

    @ViewBuilder
    private func providerBlock(_ snapshot: QuotaSnapshot, blockReorder: ReorderController) -> some View {
        let accent = Color(hex: snapshot.providerID.accentColorHex)
        // Keyed and scoped per account: two Codex accounts' "Weekly" rows
        // are different meters, with orders of their own.
        let scope = MeterOrderStore.scopeForProvider(snapshot.accountKey)
        let naturalMeters = snapshot.summaryWindows.map {
            OrderedMeter.window(
                id: MeterOrderStore.key(account: snapshot.accountKey, window: $0),
                window: $0
            )
        } + snapshot.usageCreditRows.map { OrderedMeter.readout(.credits($0)) }
            + (snapshot.availableResets.map { [OrderedMeter.readout(.resets($0))] } ?? [])
        let meterKeys = naturalMeters.map(\.id)
        let meters = meterOrderStore.ordered(naturalMeters, scope: scope, key: \.id)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ReorderGrip(
                    key: snapshot.accountKey.rawValue,
                    label: snapshot.accountDisplayName,
                    style: .lines,
                    controller: blockReorder
                )

                ProviderBrandIconView(providerID: snapshot.providerID, size: 18)
                    .frame(width: 22, height: 22)

                Text(snapshot.accountDisplayName)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let plan = snapshot.displayPlanName, !plan.isEmpty, plan != snapshot.displayName {
                    Text(plan)
                         .font(.system(size: 10, weight: .semibold))
                         .foregroundStyle(.secondary)
                 }

                Spacer(minLength: 4)

            }
            .padding(.bottom, 1)

            if meters.isEmpty {
                Text("No usage data yet")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            } else {
                ReorderableStack(
                    items: meters,
                    key: \.id,
                    spacing: 6,
                    accent: { _ in accent },
                    onMove: { key, gap in
                        meterOrderStore.move(key, toGap: gap, scope: scope, natural: meterKeys)
                    },
                    row: { meter, meterReorder in
                        compactRow(meter, accent: accent, providerID: snapshot.providerID) {
                            ReorderGrip(key: meter.id, label: meter.label, style: .lines, controller: meterReorder)
                        }
                    },
                    phantom: { meter in
                        ReorderPhantomRow {
                            compactRow(meter, accent: accent, providerID: snapshot.providerID) {
                                ReorderGripGlyph()
                            }
                        }
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func compactRow<Leading: View>(
        _ meter: OrderedMeter,
        accent: Color,
        providerID: ProviderID,
        @ViewBuilder leading: @escaping () -> Leading
    ) -> some View {
        switch meter {
        case .window(_, let window):
            compactMeterRow(window: window, accent: accent, providerID: providerID, leading: leading)
        case .readout(let readout):
            CompactReadoutRow(readout: readout, showsProvider: false, leading: leading)
        }
    }

    @ViewBuilder
    private func compactMeterRow<Leading: View>(
        window: QuotaWindow,
        accent: Color,
        providerID: ProviderID,
        @ViewBuilder leading: () -> Leading
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                leading()

                Text(window.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let resetDate = window.resetDate {
                    Text("Resets \(resetDate.absoluteResetString)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text(percentageText(for: window, providerID: providerID))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(usageColor(for: window.fractionUsed, accentColor: accent))
                    .lineLimit(1)
                    .monospacedDigit()
                    .frame(minWidth: 38, alignment: .trailing)
            }

            if window.hasExplicitLimit {
                QuotaProgressBar(
                    fraction: window.fractionUsed,
                    accentColor: accent,
                    height: 4,
                    pace: window.pace(providerID: providerID),
                    segmentCount: window.segmentCount(for: providerID)
                )
            }
        }
    }

    private func percentageText(for window: QuotaWindow, providerID: ProviderID) -> String {
        compactMeterValueText(for: window, providerID: providerID)
    }
}

