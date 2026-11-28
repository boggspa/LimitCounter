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
    static func importCopy(for providerID: ProviderID) -> ImportCopy {
        ImportCopy(
            sectionTitle: importSectionTitle(providerID),
            buttonTitle: importButtonTitle(providerID),
            helpText: importHelpText(providerID)
        )
    }
    /// Import copy for one account. A secondary account of a folder-based
    /// provider is set up from a different folder than the primary, and the
    /// copy says which one; everything else reads exactly as the primary does.
    static func importCopy(for providerID: ProviderID, account: ProviderAccountKey) -> ImportCopy {
        guard !account.isPrimary else { return importCopy(for: providerID) }
        switch providerID {
        case .claude:
            return ImportCopy(
                sectionTitle: "Grant This Account's Config Folder",
                buttonTitle: "Select the CLAUDE_CONFIG_DIR folder...",
                helpText: "Choose the config folder this account runs from — the folder your `CLAUDE_CONFIG_DIR` points at, such as `~/.claude-work`. Limit Counter names that folder's Keychain item the way Claude Code does (a hash of the folder path) and only ever reads it; Claude Code stays the only thing that signs in or renews."
            )
        case .openai:
            return ImportCopy(
                sectionTitle: "Grant This Account's CODEX_HOME Folder",
                buttonTitle: "Select the CODEX_HOME folder...",
                helpText: "Choose the folder this Codex account runs from — the folder your `CODEX_HOME` points at, such as `~/.codex-work`. Limit Counter follows `auth.json` token rotation inside that grant."
            )
        default:
            return importCopy(for: providerID)
        }
    }
}

extension ProviderSetupPolicy {
    /// What a second account of this provider is made from, for the setup page.
    static func additionalAccountHint(for providerID: ProviderID) -> String {
        switch providerID {
        case .claude:
            return "Each account is a separate Claude Code config folder — the one you launch that account with via CLAUDE_CONFIG_DIR, such as ~/.claude-work. Limit Counter reads that account's own Claude Code sign-in and transcripts. It never switches accounts for you."
        case .openai:
            return "Each account is a separate CODEX_HOME folder, such as ~/.codex-work, with its own auth.json. Grant the folder and Limit Counter follows that account's session."
        case .cursor, .x, .kimi, .ollama, .mistral, .meta, .cerebras, .qwen, .mimo:
            return "Each account is its own signed-in web session or key, imported here exactly as the primary account was."
        case .gemini, .grok, .antigravity:
            return "Each account is the separate CLI data folder that account signs in from. Grant that folder."
        default:
            return "Each account is its own key or token, entered here exactly as the primary account's was."
        }
    }
    static func importSectionTitle(_ providerID: ProviderID) -> String {
        switch providerID {
        case .x:
            return "Connect Your X Subscription"
        case .openai:
            return "Grant Codex Session Access"
        case .kimi:
            return "Import Kimi CLI Folder"
        case .antigravity:
            return "Grant Antigravity CLI Session Access"
        case .mistral:
            return "Grant Vibe Metadata Access"
        case .meta:
            return "Grant Muse Data Access"
        case .cerebras:
            return "Import Analytics Report"
        default:
            return "Import from File"
        }
    }
    static func importButtonTitle(_ providerID: ProviderID) -> String {
        switch providerID {
        case .x:
            return "Select Cursor account data..."
        case .openai:
            return "Select ~/.codex folder..."
        case .grok:
            return "Select Grok folder..."
        case .kimi:
            return "Select ~/.kimi-code..."
        case .antigravity:
            return "Select Antigravity data folder..."
        case .mistral:
            return "Select ~/.vibe..."
        case .meta:
            return "Select ~/.local/share/muse..."
        case .cerebras:
            return "Select Cerebras CSV..."
        default:
            return "Select credential file..."
        }
    }
    static func importHelpText(_ providerID: ProviderID) -> String {
        switch providerID {
        case .x:
            return "Connect the Cursor account included in your X Subscription, using its web session or its globalStorage folder. The weekly allowance is shared with Grok and Grok Bot."
        case .openai:
            return "Grant access to the full `~/.codex` folder. Limit Counter can then follow `auth.json` token rotation inside that grant without another prompt after a Codex CLI update."
        case .grok:
            return "Grant access to your local `~/.grok` folder so Limit Counter can run the Grok CLI usage screen."
        case .kimi:
            return "Select the folder in the macOS picker so Limit Counter receives persistent read/write access for Kimi's rotating OAuth session."
        case .antigravity:
            return "Grant read-only access to `~/.gemini/antigravity-cli`. Limit Counter requests the Antigravity quota summary on a 4→7→16→3→21 minute loop (or immediately on manual refresh)."
        case .mistral:
            return "Grant access to `~/.vibe`. Limit Counter estimates Vibe spend TaskWraith-style from `meta.json` plus character lengths in `messages.jsonl` (content is not stored)."
        case .meta:
            return "Grant access to `~/.local/share/muse`. Limit Counter projects spend from Muse `session.jsonl` tokens × catalog rates. Meta has no balance API."
        case .cerebras:
            return "Import a report downloaded from Cerebras Console Analytics. The latest CSV in a selected folder is used."
        default:
            return "Import credentials from a JSON or text file you exported from the provider."
        }
    }
    /// Writing a blank value *removes* the key rather than storing "". Several
    /// providers treat a present-but-empty field differently from an absent one,
    /// so this distinction is load-bearing.
    static func setExtraField(
        _ key: String,
        to value: String,
        in extraFields: inout [String: String]
    ) {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            extraFields.removeValue(forKey: key)
        } else {
            extraFields[key] = value
        }
    }
}
