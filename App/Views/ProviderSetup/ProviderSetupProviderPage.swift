import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.

// MARK: - ProviderSetupProviderPage

/// A configured provider answers one question — "is it working?" — in three
/// lines. Everything else is reachable but invisible until asked for.
struct ProviderSetupProviderPage: View {
    @ObservedObject var model: ProviderSetupModel
    let providerID: ProviderID
    var onConfigure: () -> Void

    @State var showAddAccount = false
    @State var accountPendingRemoval: ProviderAccountKey?
    @State var showRemoveProvider = false

    var accent: Color { Color(hex: providerID.accentColorHex) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)

                    ProviderBrandIconView(providerID: providerID, size: 52)
                        .padding(.bottom, 24)

                    Text(headline)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 16)

                    Text(bodyCopy)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 24)

                    Button(primaryLabel, action: onConfigure)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .tint(accent)

                    if let banner = model.banner, bannerBelongsHere(banner) {
                        bannerView(banner)
                            .padding(.top, 16)
                    }

                    if providerID.supportsAdditionalAccounts {
                        accountsBlock
                            .padding(.top, 32)
                    }

                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
            }
            .scrollContentBackground(.hidden)

            Divider().opacity(0.16)

            HStack {
                if model.health(for: providerID).isConnected {
                    Button("Reconnect", action: onConfigure)
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                // Offered in every state: a provider that needs attention is
                // the one most likely to be unwanted.
                Button("Remove…") { showRemoveProvider = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .confirmationDialog(
            "Remove \(providerID.displayName)?",
            isPresented: $showRemoveProvider,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { model.removeProvider(providerID) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its stored credentials, extra accounts and browser sign-in on this Mac are deleted, and it leaves the dashboard. Add it back any time from Add provider.")
        }
    }

    // MARK: Additional accounts








}


#endif
