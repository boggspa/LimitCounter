import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseModelCatalogRateLoader

enum MuseModelCatalogRateLoader {
    static func load(from dataHomeURL: URL, modelId: String) -> MuseModelRate? {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let root = normalizedMuseDataHomeURL(dataHomeURL)
        let catalogDir = root.appendingPathComponent("model-catalog", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: catalogDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }

        for fileURL in entries where fileURL.pathExtension.lowercased() == "json" {
            guard let data = boundedFileData(at: fileURL, maximumBytes: 4 * 1_024 * 1_024),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json["rows"] as? [Any] else { continue }
            for row in rows {
                guard let record = row as? [String: Any] else { continue }
                let mid = stringValue(record["model_id"])
                    ?? stringValue(record["id"])
                    ?? stringValue(record["model"])
                guard mid == id, let rate = parseCost(record["cost"]) else { continue }
                return rate
            }
        }
        return nil
    }

    static func parseCost(_ cost: Any?) -> MuseModelRate? {
        guard let record = cost as? [String: Any] else { return nil }
        guard let input = finiteNumber(record["input"]),
              let output = finiteNumber(record["output"]),
              let cached = finiteNumber(record["cached"]),
              input >= 0, output >= 0, cached >= 0 else { return nil }
        let currency = stringValue(record["currency"])?.uppercased() ?? "USD"
        return MuseModelRate(
            inputUsdPerMillion: input,
            outputUsdPerMillion: output,
            cachedUsdPerMillion: cached,
            currency: currency
        )
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number.isFinite ? number : nil
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            let double = number.doubleValue
            return double.isFinite ? double : nil
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let double = Double(trimmed), double.isFinite else { return nil }
            return double
        default:
            return nil
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

