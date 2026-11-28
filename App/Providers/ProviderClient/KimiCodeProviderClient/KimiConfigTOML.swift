import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiConfigTOML

/// Reads the few `config.toml` strings that choose Kimi Code's deployment.
///
/// Not a TOML parser: it follows table headers, dotted keys, one-level inline
/// tables and plain strings, and steps over multi-line strings and arrays so
/// their contents are never mistaken for tables.
nonisolated enum KimiConfigTOML {
    struct ManagedProvider: Equatable {
        var baseURL: String?
        var oauthHost: String?
    }

    private static let providerPath = ["providers", "managed:kimi-code"]

    static func managedKimiCodeProvider(in text: String) -> ManagedProvider {
        var provider = ManagedProvider()
        var table: [String] = []
        var multilineStringDelimiter: String?
        var openBrackets = 0

        for rawLine in text.components(separatedBy: .newlines) {
            if let delimiter = multilineStringDelimiter {
                if rawLine.contains(delimiter) {
                    multilineStringDelimiter = nil
                }
                continue
            }
            if openBrackets > 0 {
                openBrackets += bracketBalance(rawLine)
                continue
            }

            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            if line.hasPrefix("[") {
                // `[[...]]` starts an array of tables: nothing read here.
                table = line.hasPrefix("[[") ? ["[["] : headerPath(line)
                continue
            }
            guard let equals = firstIndexOutsideQuotes(of: "=", in: line) else {
                continue
            }

            let key = table + dottedKey(String(line[..<equals]))
            let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            for delimiter in ["\"\"\"", "'''"] where value.hasPrefix(delimiter) {
                if !value.dropFirst(3).contains(delimiter) {
                    multilineStringDelimiter = delimiter
                }
            }
            if multilineStringDelimiter != nil {
                continue
            }
            if value.hasPrefix("[") {
                openBrackets = bracketBalance(value)
                continue
            }
            if value.hasPrefix("{") {
                for (innerKey, innerValue) in inlineTable(value) {
                    record(innerValue, at: key + innerKey, in: &provider)
                }
                continue
            }
            if let string = stringValue(value) {
                record(string, at: key, in: &provider)
            }
        }
        return provider
    }

    private static func record(_ value: String, at key: [String], in provider: inout ManagedProvider) {
        switch key {
        case providerPath + ["base_url"]:
            provider.baseURL = value
        case providerPath + ["oauth", "oauth_host"]:
            provider.oauthHost = value
        default:
            break
        }
    }

    private static func headerPath(_ line: String) -> [String] {
        guard let close = firstIndexOutsideQuotes(of: "]", in: line) else { return [] }
        return dottedKey(String(line[line.index(after: line.startIndex)..<close]))
    }

    /// `providers."managed:kimi-code".oauth` → its parts, quotes removed.
    private static func dottedKey(_ key: String) -> [String] {
        splitOutsideQuotes(key, on: ".").map {
            let part = $0.trimmingCharacters(in: .whitespaces)
            return stringValue(part) ?? part
        }
    }

    /// The `key = value` pairs of an inline table such as
    /// `{ storage = "file", oauth_host = "https://auth.kimi.ai" }`.
    private static func inlineTable(_ value: String) -> [([String], String)] {
        guard let close = value.lastIndex(of: "}") else { return [] }
        let body = String(value[value.index(after: value.startIndex)..<close])
        return splitOutsideQuotes(body, on: ",").compactMap { pair in
            guard let equals = firstIndexOutsideQuotes(of: "=", in: pair),
                  let string = stringValue(
                    String(pair[pair.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                  ) else {
                return nil
            }
            return (dottedKey(String(pair[..<equals])), string)
        }
    }

    /// A basic (`"…"`) or literal (`'…'`) string at the start of `value`.
    private static func stringValue(_ value: String) -> String? {
        if value.hasPrefix("'") {
            let body = value.dropFirst()
            guard let close = body.firstIndex(of: "'") else { return nil }
            return String(body[..<close])
        }
        guard value.hasPrefix("\"") else { return nil }

        var result = ""
        var escaping = false
        for character in value.dropFirst() {
            if escaping {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                default: result.append(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else if character == "\"" {
                return result
            } else {
                result.append(character)
            }
        }
        return nil
    }

    /// How many more `[` than `]` a line opens, outside strings and comments.
    private static func bracketBalance(_ line: String) -> Int {
        var balance = 0
        scanOutsideQuotes(line) { character, _ in
            if character == "[" { balance += 1 }
            if character == "]" { balance -= 1 }
            return character == "#"
        }
        return balance
    }

    private static func firstIndexOutsideQuotes(of target: Character, in text: String) -> String.Index? {
        var found: String.Index?
        scanOutsideQuotes(text) { character, index in
            if character == target {
                found = index
                return true
            }
            return false
        }
        return found
    }

    private static func splitOutsideQuotes(_ text: String, on separator: Character) -> [String] {
        var parts: [String] = []
        var start = text.startIndex
        scanOutsideQuotes(text) { character, index in
            if character == separator {
                parts.append(String(text[start..<index]))
                start = text.index(after: index)
            }
            return false
        }
        parts.append(String(text[start...]))
        return parts
    }

    /// Calls `visit` for each character outside a quoted string until it
    /// returns `true`.
    private static func scanOutsideQuotes(
        _ text: String,
        _ visit: (Character, String.Index) -> Bool
    ) {
        var quote: Character?
        var escaping = false
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                if escaping {
                    escaping = false
                } else if open == "\"", character == "\\" {
                    escaping = true
                } else if character == open {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if visit(character, index) {
                return
            }
            index = text.index(after: index)
        }
    }
}

