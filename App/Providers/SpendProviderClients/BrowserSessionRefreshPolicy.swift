import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - BrowserSessionRefreshPolicy

nonisolated enum BrowserSessionRefreshPolicy {
    static func allowsNavigation(to url: URL, dashboardHost: String) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        if host == dashboardHost { return true }
        // The console obtains a short-lived ticket through Alibaba's own
        // account service even when its Google/GitHub SSO is still valid.
        if dashboardHost == "modelstudio.console.alibabacloud.com" {
            return ["alibabacloud.com", "aliyun.com"].contains {
                host == $0 || host.hasSuffix("." + $0)
            }
        }
        return false
    }

    static func validatedURL(_ value: String?, fallback: URL) -> URL {
        guard let value, let url = URL(string: value),
              url.scheme == "https", url.host == fallback.host,
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return fallback }
        return url
    }

    static func cacheKey(url: URL, sessionID: String) -> String {
        let digest = SHA256.hash(data: Data("\(url.absoluteString)|\(sessionID)".utf8))
        return "browserMeter.v1." + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func shouldSeedCookies(existing: [HTTPCookie], host: String, now: Date = Date()) -> Bool {
        !existing.contains {
            let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return (host == domain || host.hasSuffix("." + domain))
                && ($0.expiresDate.map { $0 > now } ?? true)
        }
    }
}

