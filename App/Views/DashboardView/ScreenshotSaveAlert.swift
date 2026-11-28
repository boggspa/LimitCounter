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





#if os(macOS)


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
