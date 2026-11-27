import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif

// MARK: - ScreenshotSaveAlert

#if os(iOS)
struct ScreenshotSaveAlert {
    let title: String
    let message: String
    let offersSettings: Bool
}
#endif

struct UsageAlertToastView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var celebrationIsActive = false

    let alert: CloudAlertPayload
    let pendingCount: Int
    let onOpen: () -> Void
    let onDismiss: () -> Void

    private var accent: Color {
        Color(hex: alert.providerID.accentColorHex)
    }

    private var badgeTitle: String {
        alert.badgeTitle
    }

    var body: some View {
        GlassCardContainer(style: .hud, accent: accent, cornerRadius: 16) {
            HStack(alignment: .top, spacing: 10) {
                ProviderBrandIconView(providerID: alert.providerID, size: 28)

                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(alert.title)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)

                            Spacer(minLength: 8)

                            Text(badgeTitle)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.14), in: Capsule(style: .continuous))
                        }

                        if let windowLabel = alert.windowLabel, !windowLabel.isEmpty {
                            Text(windowLabel)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                        }

                        Text(alert.body)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 7) {
                            Image(systemName: "clock")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Noticed \(alert.createdAt.relativeString)")
                                .font(.system(size: 10, weight: .semibold))

                            if pendingCount > 1 {
                                Text("+\(pendingCount - 1)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(accent.opacity(0.24), in: Capsule(style: .continuous))
                            }
                        }
                        .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss reset alert")
            }
        }
        .frame(maxWidth: 360, alignment: .topTrailing)
        .overlay {
            if alert.kind.isUsageReset {
                ResetCelebrationEffect(
                    accent: accent,
                    reduceMotion: reduceMotion,
                    isAnimated: celebrationIsActive
                )
            }
        }
        .shadow(color: accent.opacity(0.30), radius: 22, y: 8)
        .task(id: alert.signature) {
            let remaining = 12 - Date().timeIntervalSince(alert.createdAt)
            guard !reduceMotion, remaining > 0 else {
                celebrationIsActive = false
                return
            }

            celebrationIsActive = true
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            celebrationIsActive = false
        }
    }
}

struct ResetCelebrationEffect: View {
    let accent: Color
    let reduceMotion: Bool
    let isAnimated: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion || !isAnimated)) { timeline in
            let phase = reduceMotion || !isAnimated
                ? 0.0
                : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3) / 3

            ResetCelebrationFrame(
                accent: accent,
                phase: phase,
                reduceMotion: reduceMotion || !isAnimated
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ResetCelebrationFrame: View {
    let accent: Color
    let phase: Double
    let reduceMotion: Bool

    private let sparkCount = 7

    private var rainbow: AngularGradient {
        AngularGradient(
            colors: [accent, .cyan, .blue, .purple, .pink, .orange, .yellow, .green, accent],
            center: .center,
            angle: .degrees(phase * 360)
        )
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(rainbow, lineWidth: 2)
                    .shadow(color: accent.opacity(0.55), radius: 7)

                ForEach(0..<sparkCount, id: \.self) { index in
                    ResetOrbitingSpark(
                        index: index,
                        count: sparkCount,
                        phase: phase,
                        reduceMotion: reduceMotion,
                        containerSize: proxy.size
                    )
                }
            }
        }
    }
}

struct ResetOrbitingSpark: View {
    let index: Int
    let count: Int
    let phase: Double
    let reduceMotion: Bool
    let containerSize: CGSize

    private var angle: Double {
        (Double(index) / Double(count) + phase) * Double.pi * 2
    }

    private var pulse: Double {
        guard !reduceMotion else { return 0.72 }
        return 0.45 + 0.55 * ((sin(phase * Double.pi * 6 + Double(index)) + 1) / 2)
    }

    private var sparkPosition: CGPoint {
        CGPoint(
            x: containerSize.width / 2 + cos(angle) * max(0, containerSize.width / 2 - 7),
            y: containerSize.height / 2 + sin(angle) * max(0, containerSize.height / 2 - 7)
        )
    }

    var body: some View {
        Image(systemName: index.isMultiple(of: 2) ? "sparkle" : "bolt.fill")
            .font(.system(size: index.isMultiple(of: 2) ? 8 : 6, weight: .bold))
            .foregroundStyle(sparkColor)
            .shadow(color: sparkColor.opacity(0.85), radius: 4)
            .scaleEffect(0.82 + pulse * 0.38)
            .opacity(pulse)
            .position(sparkPosition)
    }

    private var sparkColor: Color {
        switch index % 6 {
        case 0: return .cyan
        case 1: return .blue
        case 2: return .purple
        case 3: return .pink
        case 4: return .orange
        default: return .green
        }
    }
}

#if os(macOS)
struct SidebarUtilityRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let accent: Color
    let isActive: Bool
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(action: action) {
                    rowContent
                }
                .buttonStyle(.plain)
            } else {
                rowContent
            }
        }
    }

    private var rowContent: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(isActive ? accent : .secondary)
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(isActive ? 0.075 : 0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isActive ? .white : .secondary)
                Text(subtitle)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isActive ? accent.opacity(0.105) : Color.white.opacity(0.028))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isActive ? accent.opacity(0.20) : Color.white.opacity(0.055), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct ProviderSidebarRow: View {
    let providerID: ProviderID
    let snapshot: QuotaSnapshot?
    let isVisible: Bool

    private var accent: Color { Color(hex: providerID.accentColorHex) }

    var body: some View {
        HStack(spacing: 9) {
            ProviderBrandIconView(providerID: providerID, size: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(providerID.displayName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isVisible ? .white.opacity(0.88) : .secondary)

                Text(statusText)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
                .shadow(color: statusColor.opacity(isVisible ? 0.45 : 0), radius: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(Color.white.opacity(isVisible ? 0.032 : 0.018), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(isVisible ? 0.075 : 0.035), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var statusText: String {
        guard isVisible else { return "Hidden" }
        guard let snapshot else { return "No snapshot" }

        switch snapshot.fetchState {
        case .success:
            return snapshot.hasContent ? "Live data" : "No data"
        case .error:
            return "Update failed"
        case .notConfigured:
            return "Setup required"
        }
    }

    private var statusColor: Color {
        guard isVisible else { return .secondary.opacity(0.55) }
        guard let snapshot else { return .secondary.opacity(0.65) }

        switch snapshot.fetchState {
        case .success:
            return snapshot.hasContent ? accent : .secondary.opacity(0.70)
        case .error:
            return .red
        case .notConfigured:
            return Color(hex: "#F59E0B")
        }
    }
}

struct StatusReadoutRow: View {
    let title: String
    let value: String
    let color: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
        }
    }
}

struct HeaderMetricPill: View {
    let title: String
    let value: String
    let accent: Color

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 8, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 17, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.20), lineWidth: 1)
        )
    }
}
#endif

enum DashboardCardItem: Identifiable {
    case snapshot(QuotaSnapshot)
    case combinedCodex(usageSnapshot: QuotaSnapshot, telemetrySnapshot: QuotaSnapshot)
    case heatmap(snapshots: [QuotaSnapshot], modelUsage: ModelUsageArchive)

    /// Per account: two accounts of one provider are two cards, and a
    /// shared id made SwiftUI draw one account's card in both places.
    var id: String {
        orderKey.rawValue
    }

    /// What the card is called, for its grip and its phantom.
    var title: String {
        switch self {
        case .snapshot(let snapshot):
            return snapshot.accountDisplayName
        case .combinedCodex(let usageSnapshot, _):
            return usageSnapshot.accountDisplayName
        case .heatmap:
            return "Activity"
        }
    }

    /// The account the card belongs to, which is also its place in the order.
    var orderKey: ProviderAccountKey {
        switch self {
        case .snapshot(let snapshot):
            return snapshot.providerID == .codexTelemetry ? .primary(.openai) : snapshot.accountKey
        case .combinedCodex(let usageSnapshot, _):
            return usageSnapshot.accountKey
        case .heatmap:
            return .primary(.heatmap)
        }
    }

    var navigationRoute: DashboardRoute? {
        switch self {
        case .snapshot(let snapshot):
            return .provider(snapshot)
        case .combinedCodex(let usageSnapshot, let telemetrySnapshot):
            return .codexCombined(usageSnapshot: usageSnapshot, telemetrySnapshot: telemetrySnapshot)
        case .heatmap:
            return .modelUsage
        }
    }

    @ViewBuilder
    func cardView(isRefreshing: Bool) -> some View {
        switch self {
        case .snapshot(let snapshot):
            QuotaCardView(snapshot: snapshot, isRefreshing: isRefreshing)
        case .combinedCodex(let usageSnapshot, let telemetrySnapshot):
            CodexOverviewCardView(
                usageSnapshot: usageSnapshot,
                telemetrySnapshot: telemetrySnapshot,
                isRefreshing: isRefreshing
            )
        case .heatmap(let snapshots, let modelUsage):
            LLMActivityHeatmapView(snapshots: snapshots, modelUsage: modelUsage)
        }
    }
}

enum DashboardRoute: Hashable {
    case modelUsage
    case provider(_ snapshot: QuotaSnapshot)
    case codexCombined(usageSnapshot: QuotaSnapshot, telemetrySnapshot: QuotaSnapshot)
}

/// A compact meter row paired with an identity that survives a refresh.
///
/// `QuotaWindow.id` is a fresh UUID every time a provider is read, and
/// `ForEach` needs a KeyPath rather than a closure, so the stable key is
/// carried beside the window instead of being derived inside the loop. Keying
/// on the per-fetch UUID would rebuild every row on every refresh, which is
/// invisible right up until it tears down a drag mid-gesture.
enum OrderedMeter: Identifiable {
    case window(id: String, window: QuotaWindow)
    case readout(CompactReadout)

    var id: String {
        switch self {
        case .window(let id, _): return id
        case .readout(let readout): return readout.id
        }
    }

    var label: String {
        switch self {
        case .window(_, let window): return window.label
        case .readout(let readout): return readout.title
        }
    }
}

/// Shared presentation for the two supplemental compact lines.
enum CompactReadout: Identifiable {
    case credits(QuotaUsageCredits)
    case resets(QuotaAvailableResets)

    var id: String {
        switch self {
        case .credits(let row): return row.id
        case .resets(let row): return row.id
        }
    }
    var providerID: ProviderID {
        switch self {
        case .credits(let row): return row.providerID
        case .resets(let row): return row.providerID
        }
    }
    var label: String {
        switch self {
        case .credits(let row): return row.label
        case .resets(let row): return row.label
        }
    }
    var title: String {
        switch self {
        case .credits: return "Usage Credits"
        case .resets: return "Resets Available"
        }
    }
    var valueText: String {
        switch self {
        case .credits(let row): return row.valueText
        case .resets(let row): return row.valueText
        }
    }
    var detail: String {
        switch self {
        case .credits(let row): return row.detail
        case .resets(let row): return row.detail
        }
    }
    var hasValue: Bool {
        switch self {
        case .credits(let row): return row.balance != nil
        case .resets(let row): return row.summary != nil
        }
    }
}

// MARK: - Compact Layout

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

/// Trailing value for a compact meter row: currency meters show the
/// amount, capped meters the percentage, and uncapped meters whatever
/// raw total the provider reported.
func compactMeterValueText(for window: QuotaWindow, providerID: ProviderID) -> String {
    if window.isCurrencyMetric {
        return window.leadingValueText(for: providerID)
    }
    if window.hasExplicitLimit {
        return "\(window.percentageUsed)%"
    }
    return window.leadingValueText
}
