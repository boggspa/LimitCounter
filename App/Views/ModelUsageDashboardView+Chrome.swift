import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - ModelUsageDashboardView (extension)

extension ModelUsageDashboardView {
    var header: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Text("Model usage").font(.system(size: 13, weight: .bold))
                Spacer(minLength: 4)
                if appState.isIndexingModelUsage { ProgressView().controlSize(.mini) }
            }
            if let status = appState.modelUsageStatus {
                Text(status).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(2)
            }
            if let error = appState.modelUsageSyncError {
                Label(error, systemImage: "icloud.slash").font(.system(size: 9)).foregroundStyle(.orange)
            }
        }
    }
    var emptyState: some View {
        StackCard(accent: .white) {
            StackSection(title: "No history yet", caption: "Collected on Mac · iCloud to iPhone") {
                Text("Connect Codex, Claude, Grok, Gemini, Kimi or Mistral Vibe in Providers, or TaskWraith in Settings.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Button("Refresh") { appState.refreshModelUsage() }
                    .controlSize(.small).disabled(appState.isIndexingModelUsage)
            }
        }
    }
    var windowPicker: some View {
        Picker("Time window", selection: $window) {
            ForEach(ModelUsageWindow.allCases) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).labelsHidden().fixedSize()
    }
    var rates: some View {
        StackSection(title: "Rates", caption: "\(ModelRateCatalog.rates.count) rows · \(ModelRateCatalog.version)") {
            DisclosureGroup("API rates & context windows", isExpanded: $showRates) {
                TextField("Search model or provider", text: $rateSearch).textFieldStyle(.roundedBorder).controlSize(.small).padding(.vertical, 4)
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(ModelRateCatalog.rates.filter { rateSearch.isEmpty || $0.id.localizedCaseInsensitiveContains(rateSearch) }) { rate in
                        DisclosureGroup {
                            Text(rate.notes ?? "Standard API rate from the imported catalog.").font(.system(size: 10)).foregroundStyle(.secondary)
                            if let threshold = rate.threshold {
                                Text("Prompt ≥ \(ModelUsageFormat.tokens(threshold)): input \(ModelUsageFormat.rate(rate.longInput)), cached \(ModelUsageFormat.rate(rate.longCached)), output \(ModelUsageFormat.rate(rate.longOutput)) per million. Every token uses the long-context tier.")
                                    .font(.system(size: 10)).foregroundStyle(.orange)
                            }
                            if let url = URL(string: rate.url), url.scheme == "https" {
                                Link("Pricing source", destination: url).font(.system(size: 10)).padding(.top, 2)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Circle().fill(UsageColor.provider(ModelUsageDisplayIdentity.provider(model: rate.model, source: rate.provider))).frame(width: 6, height: 6)
                                    Text(rate.model).font(.system(size: 11, weight: .semibold))
                                }
                                Text("\(rate.provider.capitalized) · \(rate.isLocalInference ? "Local inference" : rate.status.title) · \(rate.context.map { ModelUsageFormat.tokens(Double($0)) + " context" } ?? "context not listed")")
                                    .font(.system(size: 9)).foregroundStyle(.secondary)
                                if rate.status == .estimated && !rate.isLocalInference {
                                    Text("In \(ModelUsageFormat.rate(rate.input))  ·  Cache \(ModelUsageFormat.rate(rate.cached))  ·  Out \(ModelUsageFormat.rate(rate.output)) / 1M")
                                        .font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Divider().overlay(Color.white.opacity(0.08))
                    }
                }
            }.font(.system(size: 10, weight: .semibold))
        }
    }
}
