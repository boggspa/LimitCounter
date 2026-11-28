import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.

// MARK: - AddAccountPopover

/// Names the new account and opens its form. The label is presentation only —
/// see `ProviderAccountKey` — so it can be changed later without consequence.
struct AddAccountPopover: View {
    @ObservedObject var model: ProviderSetupModel
    let providerID: ProviderID
    @Binding var isPresented: Bool
    @State private var label = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add \(providerID.displayName) account")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("Label, e.g. Work", text: $label)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            Text("Use a name, not an email: the label appears on the card, in the menu bar and in the widget.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    private func add() {
        model.addAccount(for: providerID, label: label)
        isPresented = false
    }
}


#endif
