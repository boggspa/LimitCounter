import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - museDefaultDataHomeURL

/// Default Muse data home (`~/.local/share/muse`), unwrapping macOS container home paths.
func museDefaultDataHomeURL() -> URL {
    let homePath = NSHomeDirectory()
    let realHome: String
    if let range = homePath.range(of: "/Library/Containers/") {
        realHome = String(homePath[..<range.lowerBound])
    } else {
        realHome = homePath
    }
    return URL(fileURLWithPath: realHome, isDirectory: true)
        .appendingPathComponent(".local/share/muse", isDirectory: true)
}


// MARK: - normalizedMuseDataHomeURL

func normalizedMuseDataHomeURL(_ selectedURL: URL) -> URL {
    var url = selectedURL.standardizedFileURL
    if url.lastPathComponent == "session.jsonl" {
        url = url.deletingLastPathComponent()
    }
    if url.path.contains("/sessions/") || url.lastPathComponent == "sessions" {
        while url.lastPathComponent != "sessions", url.pathComponents.count > 1 {
            url = url.deletingLastPathComponent()
        }
        if url.lastPathComponent == "sessions" {
            return url.deletingLastPathComponent()
        }
    }
    if url.lastPathComponent == "muse" {
        return url
    }
    let fm = FileManager.default
    if fm.fileExists(atPath: url.appendingPathComponent("sessions", isDirectory: true).path)
        || fm.fileExists(atPath: url.appendingPathComponent("model-catalog", isDirectory: true).path) {
        return url
    }
    return url.appendingPathComponent("muse", isDirectory: true)
}


// MARK: - normalizedCurrency

func normalizedCurrency(_ value: String?) -> String {
    let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    return normalized.isEmpty ? "USD" : normalized
}


// MARK: - boundedFileData

func boundedFileData(at url: URL, maximumBytes: Int) -> Data? {
    guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
          values.isRegularFile == true,
          let fileSize = values.fileSize,
          fileSize >= 0,
          fileSize <= maximumBytes else {
        return nil
    }
    return try? Data(contentsOf: url, options: .mappedIfSafe)
}


// MARK: - positiveDouble

func positiveDouble(_ value: String?) -> Double? {
    guard let result = nonnegativeDouble(value), result > 0 else { return nil }
    return result
}


// MARK: - nonnegativeDouble

func nonnegativeDouble(_ value: String?) -> Double? {
    guard let value else { return nil }
    let cleaned = value
        .replacingOccurrences(of: "$", with: "")
        .replacingOccurrences(of: "GBP", with: "", options: .caseInsensitive)
        .replacingOccurrences(of: "EUR", with: "", options: .caseInsensitive)
        .replacingOccurrences(of: ",", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let result = Double(cleaned), result.isFinite, result >= 0 else { return nil }
    return result
}

