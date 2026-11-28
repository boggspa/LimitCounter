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
    /// Providers whose primary credential is a local path rather than a token.
    static let localPathPrimaryProviders: Set<ProviderID> = [
        .codexTelemetry, .chatgpt, .gemini, .grok, .antigravity, .cerebras, .meta
    ]
    /// Providers whose `customEndpoint` is bookmarked as a folder grant on save.
    static let localFolderProviders: Set<ProviderID> = [
        .openai, .codexTelemetry, .claude, .chatgpt, .cursor, .x, .gemini, .kimi,
        .grok, .antigravity, .mistral, .cerebras, .meta, .devin
    ]
    /// Providers that keep their existing fields when an import supplies nil.
    /// Everything else is cleared by an import, which is what makes a re-import
    /// a clean slate for those providers.
    static let fieldPreservingProviders: Set<ProviderID> = [
        .antigravity, .mistral, .deepseek, .cerebras, .meta, .qwen, .mimo
    ]
}
