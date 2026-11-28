import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif


// MARK: - RawDataDebugView

struct RawDataDebugView: View {
    /// Set when hosted as a page inside the setup sheet, where `dismiss` would
    /// tear the whole sheet down instead of returning to Preferences.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedProvider: ProviderID?

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private let store = QuotaSnapshotStore.shared
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    var body: some View {
        NavigationStack {
                      List {
                if let selectedProvider {
                    providerDetailSection(selectedProvider)
                } else {
                    providerListSection
                }
            }
            .navigationTitle(selectedProvider?.rawValue ?? "Raw Snapshot Data")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if selectedProvider != nil {
                    Button("Back") {
                        selectedProvider = nil
                    }
                }
                Button("Done") {
                    close()
                }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
    }

    private var providerListSection: some View {
        Section {
            ForEach(ProviderID.allCases, id: \.self) { providerID in
                Button {
                    selectedProvider = providerID
                } label: {
                    HStack {
                        Text(providerID.rawValue)
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                }
            }
        } header: {
            Text("Select a provider to inspect")
        }
    }

    private func providerDetailSection(_ providerID: ProviderID) -> some View {
        let snapshot = store.snapshot(for: providerID)

        return Group {
            Section(header: Text("Overview")) {
                if let snapshot {
                    InfoRow(label: "Provider", value: snapshot.providerID.rawValue)
                    InfoRow(label: "Display Name", value: snapshot.displayName)
                    InfoRow(label: "Plan", value: snapshot.displayPlanName ?? "N/A")
                    InfoRow(label: "Fetch State", value: snapshot.fetchState.rawValue)
                    InfoRow(label: "Fetched At", value: formatDate(snapshot.fetchedAt))
                    InfoRow(label: "Windows", value: "\(snapshot.windows.count)")
                    InfoRow(label: "Stats", value: "\(snapshot.stats.count)")
                    InfoRow(label: "Analytics Buckets", value: "\(snapshot.analyticsBuckets.count)")
                    InfoRow(label: "Events", value: "\(snapshot.events.count)")
                    InfoRow(label: "Signals", value: "\(snapshot.signals.count)")
                } else {
                    Text("No snapshot data available")
                        .foregroundStyle(.secondary)
                }
            }

            if let snapshot, !snapshot.events.isEmpty {
                Section(header: Text("Events (Recent 50)")) {
                    ForEach(Array(snapshot.events.prefix(50)), id: \.id) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(formatDate(event.timestamp))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let tokens = event.tokens {
                                    Text("\(Int(tokens)) tokens")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let model = event.model {
                                Text(model)
                                    .font(.caption2)
                                    .foregroundStyle(.primary)
                            }
                            Text(event.type.rawValue)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if let snapshot, !snapshot.analyticsBuckets.isEmpty {
                Section(header: Text("Analytics Buckets (Recent 50)")) {
                    ForEach(Array(snapshot.analyticsBuckets.prefix(50)), id: \.id) { bucket in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(formatDate(bucket.startDate))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(bucket.source.rawValue)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Text(bucket.model ?? bucket.note ?? "All usage")
                                .font(.caption2)
                                .foregroundStyle(.primary)
                            Text("\(bucket.totalTokens.compactString) tokens - \(bucket.requests.compactString) requests - \(formattedMetricValue(bucket.costUSD ?? 0, unit: "$"))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if let snapshot, !snapshot.stats.isEmpty {
                Section(header: Text("Stats")) {
                    ForEach(snapshot.stats, id: \.label) { stat in
                        InfoRow(label: stat.label, value: "\(stat.value) \(stat.unit)")
                    }
                }
            }

            if let snapshot, !snapshot.windows.isEmpty {
                Section(header: Text("Windows")) {
                    ForEach(snapshot.windows, id: \.self) { window in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(window.label)
                                .font(.caption)
                                .foregroundStyle(.primary)
                            if let total = window.total {
                                Text("\(Int(window.used)) / \(Int(total)) \(window.unit)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("\(Int(window.used)) \(window.unit)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let resetDate = window.resetDate {
                                Text("Resets: \(formatDate(resetDate))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section(header: Text("Raw JSON")) {
                if let snapshot, let data = try? encoder.encode(snapshot),
                   let jsonString = String(data: data, encoding: .utf8) {
                    Text(jsonString)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxHeight: 300, alignment: .topLeading)
                }
            }
        }
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
}


// MARK: - InfoRow

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .foregroundStyle(.primary)
        }
    }
}


// MARK: - SettingsProviderRowIdentity

struct SettingsProviderRowIdentity: Identifiable {
    let id: String
    let providerID: ProviderID

    init(section: String, providerID: ProviderID) {
        self.id = "\(section).\(providerID.rawValue)"
        self.providerID = providerID
    }
}

