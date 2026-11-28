import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - ImportedCookieHeaderMerger

nonisolated enum ImportedCookieHeaderMerger {
    static func mergedHeader(
        existingHeader: String,
        response: HTTPURLResponse,
        requestURL: URL,
        allowedDomains: [String],
        now: Date = Date()
    ) -> String? {
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            result[String(describing: entry.key)] = entry.value as? String
                ?? String(describing: entry.value)
        }
        return mergedHeader(
            existingHeader: existingHeader,
            responseHeaderFields: fields,
            requestURL: requestURL,
            allowedDomains: allowedDomains,
            now: now
        )
    }

    static func mergedHeader(
        existingHeader: String,
        responseHeaderFields: [String: String],
        requestURL: URL,
        allowedDomains: [String],
        now: Date = Date()
    ) -> String? {
        guard let setCookie = responseHeaderFields.first(where: {
            $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame
        })?.value else {
            return nil
        }

        let cookies = HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": setCookie],
            for: requestURL
        )
        guard !cookies.isEmpty else { return nil }

        var order: [String] = []
        var values: [String: String] = [:]
        for component in existingHeader.split(separator: ";", omittingEmptySubsequences: true) {
            let pair = component.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawName = pair.first else { continue }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if values[name] == nil {
                order.append(name)
            }
            values[name] = pair.count == 2
                ? String(pair[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
        }

        let host = requestURL.host?.lowercased() ?? ""
        let requestPath = requestURL.path.isEmpty ? "/" : requestURL.path
        var didApplyCookie = false

        for cookie in cookies {
            let cookieDomain = cookie.domain
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            guard domain(host, matches: cookieDomain),
                  allowedDomains.isEmpty || allowedDomains.contains(where: {
                      domain(cookieDomain, matches: $0.lowercased())
                          || domain(host, matches: $0.lowercased())
                  }),
                  path(requestPath, matches: cookie.path) else {
                continue
            }

            didApplyCookie = true
            if let expiresDate = cookie.expiresDate, expiresDate <= now {
                values.removeValue(forKey: cookie.name)
                order.removeAll { $0 == cookie.name }
                continue
            }

            if values[cookie.name] == nil {
                order.append(cookie.name)
            }
            values[cookie.name] = cookie.value
        }

        guard didApplyCookie else { return nil }
        return order.compactMap { name in
            values[name].map { "\(name)=\($0)" }
        }.joined(separator: "; ")
    }

    private static func domain(_ host: String, matches allowedDomain: String) -> Bool {
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let normalizedDomain = allowedDomain.trimmingCharacters(
            in: CharacterSet(charactersIn: ".")
        ).lowercased()
        return normalizedHost == normalizedDomain
            || normalizedHost.hasSuffix("." + normalizedDomain)
    }

    private static func path(_ requestPath: String, matches cookiePath: String) -> Bool {
        let normalizedCookiePath = cookiePath.isEmpty ? "/" : cookiePath
        guard normalizedCookiePath != "/" else { return true }
        guard requestPath.hasPrefix(normalizedCookiePath) else { return false }
        return requestPath.count == normalizedCookiePath.count
            || normalizedCookiePath.hasSuffix("/")
            || requestPath.dropFirst(normalizedCookiePath.count).first == "/"
    }
}

