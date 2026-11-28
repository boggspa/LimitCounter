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

    @State private var showAddAccount = false
    @State private var accountPendingRemoval: ProviderAccountKey?
    @State private var showRemoveProvider = false

    private var accent: Color { Color(hex: providerID.accentColorHex) }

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

    /// The provider's other accounts, one row each, and the way to add one.
    /// Tracking only: nothing here switches which account a CLI uses.
    private var accountsBlock: some View {
        let records = model.accounts(for: providerID)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("ACCOUNTS")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Text("\(records.count + 1)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                Button {
                    showAddAccount = true
                } label: {
                    Label("Add account", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.borderless)
                .disabled(!model.canAddAccount(for: providerID))
                .popover(isPresented: $showAddAccount, arrowEdge: .bottom) {
                    AddAccountPopover(model: model, providerID: providerID, isPresented: $showAddAccount)
                }
            }

            Text(ProviderSetupPolicy.additionalAccountHint(for: providerID))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 4) {
                accountRow(
                    label: "Primary",
                    health: model.health(for: providerID),
                    open: onConfigure,
                    remove: nil
                )
                ForEach(records) { record in
                    accountRow(
                        label: record.label,
                        health: model.accountHealth(for: record.key),
                        open: { model.page = .credential(record.key) },
                        remove: { accountPendingRemoval = record.key }
                    )
                }
            }
        }
        .frame(maxWidth: 420)
        .confirmationDialog(
            "Remove \(pendingRemovalLabel)?",
            isPresented: Binding(
                get: { accountPendingRemoval != nil },
                set: { if !$0 { accountPendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove account", role: .destructive) {
                if let key = accountPendingRemoval {
                    model.removeAccount(key)
                }
                accountPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { accountPendingRemoval = nil }
        } message: {
            Text("Its stored credential and cached readings on this Mac are deleted. The account itself is untouched.")
        }
    }

    private var pendingRemovalLabel: String {
        accountPendingRemoval.flatMap { model.accountLabel(for: $0) } ?? "account"
    }

    private func accountRow(
        label: String,
        health: ProviderSetupHealth,
        open: @escaping () -> Void,
        remove: (() -> Void)?
    ) -> some View {
        HStack(spacing: 8) {
            Group {
                switch health {
                case .connected, .autoDetected:
                    Circle().fill(accent).frame(width: 8, height: 8)
                case .needsAttention:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(hex: "#F59E0B"))
                case .notSetUp:
                    Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1.4).frame(width: 8, height: 8)
                }
            }
            .frame(width: 14)

            Text(label)
                .font(.subheadline)
                .lineLimit(1)

            Text(health.word)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(health.isConnected || health.isAttention ? "Open" : "Set up", action: open)
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))

            if let remove {
                Button(action: remove) {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove this account from Limit Counter")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label), \(health.word)")
    }

    private var headline: String {
        switch model.health(for: providerID) {
        case .connected:
            return "\(providerID.displayName) is connected"
        case .autoDetected:
            return "\(providerID.displayName) is on this Mac"
        case .needsAttention:
            return "\(providerID.displayName) needs attention"
        case .notSetUp:
            return "Set up \(providerID.displayName)"
        }
    }

    private var bodyCopy: String {
        switch model.health(for: providerID) {
        case .connected:
            return "Limit Counter is reading your usage. Nothing else is needed."
        case .autoDetected:
            return "Limit Counter can read your usage straight from files already on this Mac. Nothing leaves your Mac."
        case .needsAttention(let message):
            return message
        case .notSetUp:
            return ProviderSetupPolicy.importCopy(for: providerID).helpText
        }
    }

    private var primaryLabel: String {
        switch model.health(for: providerID) {
        case .connected: return "Open settings"
        case .autoDetected: return "Allow access"
        case .needsAttention: return "Reconnect"
        case .notSetUp: return "Set up"
        }
    }

    private func bannerBelongsHere(_ banner: ProviderSetupBanner) -> Bool {
        switch banner {
        case .saved(let id): return id == providerID
        case .error(let id, _): return id == nil || id == providerID
        }
    }

    @ViewBuilder
    private func bannerView(_ banner: ProviderSetupBanner) -> some View {
        switch banner {
        case .saved:
            Label("Saved", systemImage: "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(.green)
        case .error(_, let message):
            Text(message)
                .font(.footnote)
                .foregroundStyle(Color(hex: "#F87171"))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}


#endif
