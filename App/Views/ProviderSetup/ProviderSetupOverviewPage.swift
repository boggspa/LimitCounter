import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.

// MARK: - ProviderSetupOverviewPage

struct ProviderSetupOverviewPage: View {
    @ObservedObject var model: ProviderSetupModel
    var onRefresh: () -> Void
    var lastSyncDate: Date?

    private var attention: [ProviderID] { model.attentionProviderIDs }
    private var notSetUp: [ProviderID] { model.notSetUpProviderIDs }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if attention.isEmpty && notSetUp.isEmpty {
                    allClear
                } else {
                    header

                    ForEach(attention, id: \.self) { providerID in
                        attentionCard(providerID)
                    }

                    if !notSetUp.isEmpty {
                        if !attention.isEmpty {
                            Divider().opacity(0.16)
                        }
                        moreToTrack
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Setup")
                .font(.title2.weight(.semibold))
            Text(statusLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var statusLine: String {
        var parts: [String] = ["\(model.connectedProviderIDs.count) connected"]
        if !attention.isEmpty { parts.append("\(attention.count) need attention") }
        if !notSetUp.isEmpty { parts.append("\(notSetUp.count) not set up") }
        return parts.joined(separator: " · ")
    }

    /// The state most people see most of the time. It should feel like an empty
    /// inbox, not a dashboard.
    private var allClear: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 60)
            Image(systemName: "checkmark.circle")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text("Everything's connected.")
                .font(.title3.weight(.medium))
            if let lastSyncDate {
                Text("Last checked \(relative(lastSyncDate)).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Button("Check now", action: onRefresh)
                .buttonStyle(.borderless)
                .font(.subheadline)
                .padding(.top, 4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private func attentionCard(_ providerID: ProviderID) -> some View {
        let accent = Color(hex: providerID.accentColorHex)
        return GlassCardContainer(style: .panel, accent: accent, cornerRadius: 16) {
            HStack(alignment: .top, spacing: 12) {
                ProviderBrandIconView(providerID: providerID, size: 24)
                VStack(alignment: .leading, spacing: 4) {
                    Text(providerID.displayName)
                        .font(.subheadline.weight(.semibold))
                    if case .needsAttention(let message) = model.health(for: providerID) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                Button("Fix") { model.page = .provider(providerID) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(accent)
            }
            .padding(6)
        }
    }

    private var moreToTrack: some View {
        HStack {
            Text("\(notSetUp.count) more \(notSetUp.count == 1 ? "tool" : "tools") can be tracked.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            if let first = notSetUp.first {
                Button("Set them up") { model.page = .provider(first) }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
            }
        }
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}


#endif
