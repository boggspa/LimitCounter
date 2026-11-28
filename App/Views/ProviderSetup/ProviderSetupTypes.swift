import Combine
import Foundation

#if os(macOS)


/// How a provider row reads in the rail, and what its page opens on.

// MARK: - ProviderSetupPage

/// Which page the setup sheet's canvas is showing.
enum ProviderSetupPage: Hashable {
    case overview
    case provider(ProviderID)
    /// One account's full configuration form, hosted as a page in this sheet
    /// rather than in a window of its own. The primary account's key is the
    /// provider itself.
    case credential(ProviderAccountKey)
    case preferences
}


// MARK: - ProviderSetupHealth

/// How a provider row reads in the rail, and what its page opens on.
enum ProviderSetupHealth: Hashable {
    /// Configured and last sync was fine.
    case connected
    /// Configured, but the last sync reported something the user must fix.
    case needsAttention(String)
    /// No credential and nothing auto-discoverable.
    case notSetUp
    /// No credential, but a local source is already readable.
    case autoDetected

    var isAttention: Bool {
        if case .needsAttention = self { return true }
        return false
    }

    /// Auto-detected providers count as set up: nothing is asked of the user.
    var isConnected: Bool {
        switch self {
        case .connected, .autoDetected: return true
        case .needsAttention, .notSetUp: return false
        }
    }

    /// The rail's colour-independent word, also used as the VoiceOver label.
    var word: String {
        switch self {
        case .connected: return "Connected"
        case .autoDetected: return "Found on this Mac"
        case .needsAttention: return "Needs attention"
        case .notSetUp: return "Not set up"
        }
    }
}


// MARK: - ProviderSetupBanner

/// A short, transient result of the last action, rendered inline rather than as
/// a modal alert — an alert over a sheet is another window, which is the thing
/// this redesign is removing.
enum ProviderSetupBanner: Equatable {
    case saved(ProviderID)
    case error(providerID: ProviderID?, message: String)
}


#endif
