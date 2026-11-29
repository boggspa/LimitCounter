import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - CompactReadoutRow

/// A single line with no progress bar for credits and banked reset counts.
struct CompactReadoutRow<Leading: View>: View {
    let readout: CompactReadout
    let showsProvider: Bool
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        HStack(spacing: 8) {
            leading()
            if showsProvider {
                ProviderBrandIconView(providerID: readout.providerID, size: 13)
                    .frame(width: 16, height: 16)
            }
            Text(showsProvider ? readout.label : readout.title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            Text(readout.valueText)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(!readout.hasValue ? Color.secondary : Color(hex: readout.providerID.accentColorHex))
                .lineLimit(1)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 16)
        .help(readout.detail)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(readout.label) \(readout.title)")
        .accessibilityValue(!readout.hasValue ? readout.detail : "\(readout.valueText). \(readout.detail)")
    }
}

