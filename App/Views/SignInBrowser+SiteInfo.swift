import Combine
import SwiftUI
import WebKit




// MARK: - SignInAccountChooser

/// Makes Google and GitHub show their account chooser on every sign-in.
///
/// Both skip the chooser when the browser holds a single signed-in account that
/// has used the app before, and the importer's WebKit store usually holds just
/// one: whichever signed in first. With no chooser there is no "Use another
/// account", so every later sign-in quietly reused it. Sites that already ask
/// for a prompt of their own are left alone.
nonisolated enum SignInAccountChooser {
    /// The authorization request with the account chooser forced, or `nil` when
    /// the request should load as it is.
    ///
    /// `currentURL` is the page the request leaves, `nil` for a new popup. A
    /// request made from the provider's own pages belongs to a flow already
    /// under way — GitHub goes back to its authorize endpoint once an account
    /// is picked — and forcing the chooser again there would loop.
    static func url(forcingChoiceIn url: URL, leaving currentURL: URL?) -> URL? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              authorizationPaths[host]?.contains(url.path) == true,
              currentURL?.host?.lowercased() != host,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let names = Set((components.queryItems ?? []).map(\.name))
        // Google rejects `prompt` next to the legacy `approval_prompt`.
        guard !names.contains("prompt"), !names.contains("approval_prompt") else { return nil }
        // Appended rather than rebuilt: re-encoding the query can alter a state
        // or nonce the provider has to echo back byte for byte.
        let query = components.percentEncodedQuery ?? ""
        components.percentEncodedQuery = (query.isEmpty ? "" : query + "&") + "prompt=select_account"
        return components.url
    }

    private static let authorizationPaths: [String: Set<String>] = [
        "accounts.google.com": ["/o/oauth2/auth", "/o/oauth2/v2/auth"],
        "github.com": ["/login/oauth/authorize"]
    ]
}


// MARK: - SignInSiteData

/// Which of a data store's records belong to a site, by the registrable
/// domain WebKit names each record after ("mistral.ai" for every
/// *.mistral.ai cookie and storage area).
nonisolated enum SignInSiteData {
    static func belongs(_ recordName: String, to domains: [String]) -> Bool {
        let name = recordName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !name.isEmpty else { return false }
        return domains.contains { domain in
            let domain = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return !domain.isEmpty && (name == domain || name.hasSuffix("." + domain))
        }
    }
}


// MARK: - SignInPopupLayout

/// Where a popup sits over the page that opened it.
nonisolated enum SignInPopupLayout {
    static let titleBarHeight: CGFloat = 28
    /// Kept clear around a popup, so the page underneath still reads as the
    /// window it came from.
    static let margin: CGFloat = 16
    /// How far each nested popup steps down and right from the one below it.
    static let cascade: CGFloat = 24

    /// The content size `window.open` asked for; `nil` when the page left it to
    /// the browser, which would open a full-size tab.
    static func requestedSize(width: NSNumber?, height: NSNumber?) -> CGSize? {
        guard let width = width?.doubleValue, let height = height?.doubleValue,
              width > 0, height > 0 else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    /// The popup's frame, title bar included, in a container of `size`.
    /// `depth` is its place in the stack, 0 for the first popup.
    static func frame(requested: CGSize?, depth: Int, in size: CGSize) -> CGRect {
        let step = CGFloat(depth) * cascade
        let available = CGSize(
            width: max(size.width - 2 * margin - step, 0),
            height: max(size.height - 2 * margin - step, 0)
        )
        let wanted = requested.map {
            CGSize(width: $0.width, height: $0.height + titleBarHeight)
        } ?? available
        let popup = CGSize(
            width: min(wanted.width, available.width),
            height: min(wanted.height, available.height)
        )
        // Centred, stepped by depth, and held inside the margins.
        let x = min((size.width - popup.width) / 2 + step, size.width - margin - popup.width)
        let y = min((size.height - popup.height) / 2 + step, size.height - margin - popup.height)
        return CGRect(x: max(x, margin), y: max(y, margin), width: popup.width, height: popup.height)
    }
}

