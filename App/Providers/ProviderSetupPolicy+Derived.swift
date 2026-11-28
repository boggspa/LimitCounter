import Foundation

/// The value logic behind provider setup, lifted out of `ProviderCredentialView`
/// so it has exactly one implementation and can be tested.
///
/// Everything here is pure: no SwiftUI, no AppKit, no Keychain, and no ambient
/// filesystem access. The two genuinely I/O-shaped steps — resolving a
/// security-scoped bookmark and probing for auto-discoverable credentials —
/// either stay with the caller (`bookmarkSourceURL` names the folder to
/// bookmark, the caller creates it) or take injected probes.
///
/// Bodies were copied across verbatim, quirks included. Where a quirk looks like
/// a bug it is called out in a comment rather than tidied: several of them are
/// load-bearing for existing users' stored credentials.

// MARK: - ProviderSetupPolicy (extension)

extension ProviderSetupPolicy {
    /// The signature that decides whether a manual billing anchor moved. Only
    /// providers with a manual anchor have one; everything else is "".
    static func billingAnchorSignature(_ draft: Draft, providerID: ProviderID) -> String {
        let fields = draft.extraFields
        switch providerID {
        case .mistral:
            return [
                fields[SpendProviderCredentialField.manualSpent] ?? "",
                fields[SpendProviderCredentialField.mistralApiSpent] ?? "",
                fields[SpendProviderCredentialField.manualCurrency] ?? "",
                fields[SpendProviderCredentialField.manualResetAt] ?? ""
            ].joined(separator: "|")
        case .cerebras:
            // Cerebras alone folds the account in: its balance is per-account.
            return [
                fields[SpendProviderCredentialField.manualCurrentBalance] ?? "",
                fields[SpendProviderCredentialField.manualCurrency] ?? "",
                draft.accountIdentifier
            ].joined(separator: "|")
        case .deepseek:
            return fields[SpendProviderCredentialField.manualTopUpTotal] ?? ""
        case .meta:
            return [
                fields[SpendProviderCredentialField.manualSpent] ?? "",
                fields[SpendProviderCredentialField.manualCurrency] ?? "",
                fields[SpendProviderCredentialField.manualResetAt] ?? ""
            ].joined(separator: "|")
        case .qwen, .mimo:
            return [
                fields[SpendProviderCredentialField.manualWeeklyUsedPercent] ?? "",
                fields[SpendProviderCredentialField.manualResetAt] ?? "",
                fields[SpendProviderCredentialField.manualPlanName] ?? ""
            ].joined(separator: "|")
        default:
            return ""
        }
    }
}

extension ProviderSetupPolicy {
    /// Which session imports this draft already carries.
    static func sessionFlags(_ draft: Draft, providerID: ProviderID) -> SessionFlags {
        let fields = draft.extraFields
        var flags = SessionFlags()
        flags.cursor = (providerID == .cursor || providerID == .x) && (
            fields["cursorAuthMode"] == "cookie"
            || (fields["cursorCookieHeader"]?.isEmpty == false)
        )
        flags.kimiWeb = providerID == .kimi
            && fields["kimiWebAccessToken"]?.isEmpty == false
        flags.ollama = providerID == .ollama && (
            !draft.accessToken.isEmpty
            || (fields["ollamaCookie"]?.isEmpty == false)
        )
        flags.mistral = providerID == .mistral && (
            fields["mistralCookieHeader"]?.isEmpty == false
            || fields["mistralCookie"]?.isEmpty == false
        )
        // Meta and Cerebras used to set their "session stored" tick only in the
        // window that performed the import, so reopening the form lost it.
        // Deriving both from the stored cookie makes the tick outlive the view.
        flags.metaWeb = providerID == .meta
            && fields[SpendProviderCredentialField.metaCookieHeader]?.isEmpty == false
        flags.cerebras = providerID == .cerebras
            && fields[SpendProviderCredentialField.cerebrasCookieHeader]?.isEmpty == false
        flags.qwen = providerID == .qwen
            && fields[SpendProviderCredentialField.qwenCookieHeader]?.isEmpty == false
        flags.mimo = providerID == .mimo
            && fields[SpendProviderCredentialField.mimoCookieHeader]?.isEmpty == false
        flags.museSubscription = providerID == .meta && (
            fields[SpendProviderCredentialField.museCachedCurrentPercent]?.isEmpty == false
            || fields[SpendProviderCredentialField.museCachedWeeklyPercent]?.isEmpty == false
        )
        flags.museCli = providerID == .meta
            && fields[SpendProviderCredentialField.museCliBookmark]?.isEmpty == false
        return flags
    }
    static func status(hasCredential: Bool, canAutoDiscover: Bool) -> Status {
        if hasCredential { return .configured }
        return canAutoDiscover ? .autoDiscoverable : .needsSetup
    }
    /// Whether the app can read this provider's usage without any credential —
    /// i.e. the local source is already inside the app's reach.
    static func canAutoDiscover(
        _ providerID: ProviderID,
        home: URL,
        probes: FileProbes = .live
    ) -> Bool {
        #if os(macOS)
        if providerID == .claude {
            let claudeRoot = home.appendingPathComponent(".claude")
            let projectsDir = claudeRoot.appendingPathComponent("projects")
            return probes.fileExists(claudeRoot.path)
                && probes.fileExists(projectsDir.path)
        }
        if providerID == .codexTelemetry {
            let telemetryRoot = home.appendingPathComponent(".codex")
            let telemetryLog = telemetryRoot.appendingPathComponent("log")
            let telemetrySQLite = telemetryRoot.appendingPathComponent("logs_2.sqlite")
            let telemetrySessions = telemetryRoot.appendingPathComponent("session_index.jsonl")
            return probes.fileExists(telemetryRoot.path)
                && (probes.fileExists(telemetryLog.path)
                    || probes.fileExists(telemetrySQLite.path)
                    || probes.fileExists(telemetrySessions.path))
        }
        if providerID == .chatgpt {
            let chatGPTRoot = home.appendingPathComponent("Library/Application Support/com.openai.chat")
            let conversations = probes.contentsOfDirectory(chatGPTRoot)
            return probes.fileExists(chatGPTRoot.path)
                && !(conversations?.isEmpty ?? true)
        }
        if providerID == .devin {
            let stateDB = home.appendingPathComponent("Library/Application Support/Devin/User/globalStorage/state.vscdb")
            let backupDB = home.appendingPathComponent("Library/Application Support/Devin/User/globalStorage/state.vscdb.backup")
            return probes.isReadableFile(stateDB.path)
                || probes.isReadableFile(backupDB.path)
        }
        if providerID == .gemini {
            let geminiRoot = home.appendingPathComponent(".gemini")
            let tmpDir = geminiRoot.appendingPathComponent("tmp")
            return probes.fileExists(geminiRoot.path)
                && probes.fileExists(tmpDir.path)
        }
        if providerID == .grok {
            // Grok needs an explicit folder grant to run its CLI; finding the
            // folder is not enough to read usage.
            return false
        }
        #endif
        return false
    }
}
