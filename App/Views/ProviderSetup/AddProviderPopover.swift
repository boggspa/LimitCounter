import SwiftUI

#if os(macOS)

/// The setup sheet's left rail: navigation and status only, deliberately quiet.
///
/// Rows are grouped by status because the two questions people actually arrive
/// with are "what is broken?" and "what have I not done yet?". Each state has a
/// distinct glyph *shape* as well as a colour, so reading down the leading
/// gutter gives the whole picture before any colour is processed.

// MARK: - AddProviderPopover

/// Re-enabling a provider is the mirror of removing one, and lives in exactly
/// one place so removal is never a dead end.
struct AddProviderPopover: View {
    @ObservedObject var model: ProviderSetupModel
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Add provider")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)

            if model.disabledProviderIDs.isEmpty {
                Text("Nothing else to add.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.disabledProviderIDs, id: \.self) { providerID in
                    HStack(spacing: 8) {
                        ProviderBrandIconView(providerID: providerID, size: 16)
                        Text(providerID.displayName)
                            .font(.subheadline)
                        Spacer(minLength: 12)
                        Button("Add") {
                            model.enable(providerID)
                            isPresented = false
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .medium))
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 220)
    }
}


#endif
