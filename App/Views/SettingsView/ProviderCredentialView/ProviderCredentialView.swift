import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif

// MARK: - ProviderCredentialView

// MARK: - ProviderCredentialView
struct ProviderCredentialView: View {
    /// Which account this form edits. The primary account's key is the
    /// provider itself, which is what every pre-account caller passes.
    let account: ProviderAccountKey
    var providerID: ProviderID { account.providerID }

    @ObservedObject var accountRegistry = ProviderAccountRegistry.shared
    @State var accountLabelDraft = ""

    init(providerID: ProviderID) {
        self.init(account: .primary(providerID))
    }

    init(account: ProviderAccountKey) {
        self.account = account
    }

    @State var accessToken = ""
    @State var accountIdentifier = ""
    @State var customEndpoint = ""
    @State var isSaved = false
    @State var importError: String?
    @State var showImportError = false
    @State var detectedCredentials: [CredentialImportService.DetectedCredential] = []
    @State var cursorSessionImported = false
    @State var kimiWebSessionImported = false
    @State var ollamaSessionImported = false
    @State var mistralSessionImported = false
    @State var metaWebSessionImported = false
    @State var museSubscriptionImported = false
    @State var museCliGranted = false
    @State var museCliProbeStatus: String?
    @State var isProbingMuseCli = false
    @State var cerebrasWebSessionImported = false
    @State var qwenWebSessionImported = false
    @State var mimoWebSessionImported = false
    /// Which embedded browser sign-in has taken over the form, if any.
    @State var activeWebImport: ProviderWebImportKind?
    @State var storedExtraFields: [String: String] = [:]
    @State var codexTelemetryEndpoint = ""
    @State var codexTelemetryHasCredential = false
    @State var codexTelemetrySaved = false
    @State var loadedBillingAnchorSignature = ""

    var accent: Color { Color(hex: providerID.accentColorHex) }
    var providerDetectedCredentials: [CredentialImportService.DetectedCredential] {
        detectedCredentials.filter { $0.providerID == providerID }
    }
    var codexTelemetryDetectedCredentials: [CredentialImportService.DetectedCredential] {
        guard providerID == .openai else { return [] }
        return detectedCredentials.filter { $0.providerID == .codexTelemetry }
    }

    var usesLocalPathAsPrimaryCredential: Bool {
        ProviderSetupPolicy.localPathPrimaryProviders.contains(providerID)
    }

    var importCopy: ProviderSetupPolicy.ImportCopy {
        ProviderSetupPolicy.importCopy(for: providerID, account: account)
    }

    var importSectionTitle: String { importCopy.sectionTitle }
    var importButtonTitle: String { importCopy.buttonTitle }
    var importHelpText: String { importCopy.helpText }

    var selectedGeminiLimitPreset: GeminiLimitPreset {
        GeminiLimitPreset(
            rawValue: storedExtraFields[GeminiLimitPreset.storageKey] ?? GeminiLimitPreset.automatic.rawValue
        ) ?? .automatic
    }

    var geminiLimitPresetSelection: Binding<String> {
        Binding(
            get: { selectedGeminiLimitPreset.rawValue },
            set: { newValue in
                if newValue == GeminiLimitPreset.automatic.rawValue {
                    storedExtraFields.removeValue(forKey: GeminiLimitPreset.storageKey)
                } else {
                    storedExtraFields[GeminiLimitPreset.storageKey] = newValue
                }
            }
        )
    }

    var claudeCodeKeychainFallbackEnabled: Binding<Bool> {
        Binding(
            get: {
                ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(extraFields: storedExtraFields)
            },
            set: { isEnabled in
                ClaudeOAuthCredentialPolicy.setClaudeCodeKeychainFallbackEnabled(isEnabled, in: &storedExtraFields)
            }
        )
    }

    var minimaxBalanceAPIKey: Binding<String> {
        Binding(
            get: { storedExtraFields[MiniMaxProviderClient.balanceAPIKeyField] ?? "" },
            set: { value in
                let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if key.isEmpty {
                    storedExtraFields.removeValue(forKey: MiniMaxProviderClient.balanceAPIKeyField)
                } else {
                    storedExtraFields[MiniMaxProviderClient.balanceAPIKeyField] = key
                }
            }
        )
    }

    func webSessionImportButton(
        _ title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(accent)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        Group {
            // A sign-in takes the surface over rather than stacking a sheet on
            // top of it. Sheet-over-sheet means two backing windows, two
            // dismiss actions and two size negotiations — the exact fragility
            // this redesign exists to remove — and the form's state survives,
            // because this is the same view instance either way.
            if let activeWebImport {
                webImportPage(activeWebImport)
            } else {
                standardConfigBody
            }
        }
        // Attached out here so an import failure is reported on whichever
        // surface is showing, not only once the form comes back.
        .alert("Import Failed", isPresented: $showImportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "Could not import credentials from file.")
        }
    }

    func webImportPage(_ kind: ProviderWebImportKind) -> some View {
        let back: () -> Void = { activeWebImport = nil }
        // A failed import leaves the browser open, so the user can retry
        // without signing in again.
        let handle: (Result<CredentialImportService.ImportedCredential, Error>) -> Void = { result in
            switch result {
            case .success(let imported):
                _ = applyImportedCredential(imported)
            case .failure(let error):
                importError = error.localizedDescription
                showImportError = true
            }
        }

        return Group {
            switch kind {
            case .cursor:
                CursorSessionImportView(onImport: handle, onClose: back)
            case .kimi:
                KimiWebSessionImportView(account: account, onImport: handle, onClose: back)
            case .ollama:
                OllamaSessionImportView(onImport: handle, onClose: back)
            case .mistral:
                MistralSessionImportView(account: account, onImport: handle, onClose: back)
            case .metaWeb:
                MetaWebSessionImportView(onImport: handle, onClose: back)
            case .museSubscription:
                MuseSubscriptionImportView(onImport: handle, onClose: back)
            case .cerebras:
                CerebrasWebSessionImportView(onImport: handle, onClose: back)
            case .qwen:
                QwenWebSessionImportView(onImport: handle, onClose: back)
            case .mimo:
                MimoWebSessionImportView(onImport: handle, onClose: back)
            }
        }
        // Stable identity per importer, so a re-render of the enclosing form
        // cannot rebuild the web view and throw a half-finished sign-in back to
        // the login page.
        .id(kind)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}
