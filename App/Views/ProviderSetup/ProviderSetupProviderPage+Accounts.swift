import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.

// MARK: - ProviderSetupProviderPage

/// A configured provider answers one question — "is it working?" — in three
/// lines. Everything else is reachable but invisible until asked for.
extension ProviderSetupProviderPage {

    /// The provider's other accounts, one row each, and the way to add one.
    /// Tracking only: nothing here switches which account a CLI uses.
    var accountsBlock: some View {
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
    var pendingRemovalLabel: String {
        accountPendingRemoval.flatMap { model.accountLabel(for: $0) } ?? "account"
    }
    func accountRow(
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
}

#endif
