import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Card (full app size)

public struct QuotaCardView: View {
    let snapshot: QuotaSnapshot
    let isRefreshing: Bool
    @StateObject var disclosureStore = ProviderCardDisclosureStore.shared

    public init(snapshot: QuotaSnapshot) {
        self.init(snapshot: snapshot, isRefreshing: false)
    }

    public init(snapshot: QuotaSnapshot, isRefreshing: Bool) {
        self.snapshot = snapshot
        self.isRefreshing = isRefreshing
    }

    var accentColor: Color {
        Color(hex: snapshot.providerID.accentColorHex)
    }

    var showsTelemetryDetails: Bool {
        disclosureStore.isExpanded(for: snapshot.providerID)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            cardHeader
            Divider().overlay(Color.white.opacity(0.10))
            cardBody
        }
        .overlay(alignment: .topTrailing) {
            if hasTelemetryContent {
                telemetryToggleButton
                    .padding(.top, 8)
                    .padding(.trailing, 8)
            }
        }
        // Apply Liquid Glass via the new container-level modifier
        // instead of `.background(GlassPanel(...))`. The modifier
        // routes `.regularMaterial` + `.glassEffect()` at the correct
        // z-order so card content stays foreground regardless of
        // backing-material density.
        .glassCardBackground(accent: accentColor, cornerRadius: 16)
        .overlay {
            if isRefreshing {
                RefreshHaloOverlay(accentColor: accentColor, cornerRadius: 16)
            }
        }
    }

    // MARK: - Header






}

