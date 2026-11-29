import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseLocalUsageReader

enum MuseLocalUsageReader {

    /// What one session file reports, before pricing. Rates are applied on
    /// every read, so a catalog change reprices sessions without re-parsing
    /// them; the file itself is parsed only when it changes.
    struct SessionUsage: Codable, Equatable {
        let model: String?
        let inputTokens: Double
        let outputTokens: Double
        let cacheReadInputTokens: Double
        /// Provider-reported attributions; zero means the session is skipped.
        let reportedUsageCount: Int
        let latestRecordedAt: Date?

        enum CodingKeys: String, CodingKey {
            case model = "m"
            case inputTokens = "i"
            case outputTokens = "o"
            case cacheReadInputTokens = "c"
            case reportedUsageCount = "u"
            case latestRecordedAt = "r"
        }
    }



    /// session.jsonl bytes: the whole file up to `maximumBytes`, otherwise the
    /// leading `maximumBytes` cut back to its last newline. Empty when no
    /// complete line remains; nil only when the file cannot be read, which is
    /// worth retrying rather than caching.
    static func sessionJSONLData(at url: URL, maximumBytes: Int) -> Data? {
        if let data = boundedFileData(at: url, maximumBytes: maximumBytes) {
            return data
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: maximumBytes)
        guard data.count >= maximumBytes else { return data }
        // Only a truncated prefix read drops its trailing incomplete line.
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return Data() }
        return data[data.startIndex..<lastNewline]
    }

    /// Calls `body` with each line of `data`, split exactly where
    /// `split(whereSeparator: \.isNewline)` splits its decoded text: at LF,
    /// VT, FF, CR, NEL, LINE SEPARATOR and PARAGRAPH SEPARATOR, skipping
    /// empty lines. Each of those always forms its own grapheme (CR LF
    /// aside, which yields an empty line here), and UTF-8 never hides one
    /// inside another sequence, so scanning bytes finds the same breaks
    /// without walking a multi-megabyte file Character by Character.
    static func forEachLine(in data: Data, _ body: (Data) -> Void) {
        var lines: [Range<Int>] = []
        data.withUnsafeBytes { bytes in
            var lineStart = 0
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                let separatorLength: Int
                if byte >= 0x0A, byte <= 0x0D {
                    separatorLength = 1
                } else if byte == 0xC2, index + 1 < bytes.count, bytes[index + 1] == 0x85 {
                    separatorLength = 2
                } else if byte == 0xE2, index + 2 < bytes.count, bytes[index + 1] == 0x80,
                          bytes[index + 2] == 0xA8 || bytes[index + 2] == 0xA9 {
                    separatorLength = 3
                } else {
                    index += 1
                    continue
                }
                if index > lineStart { lines.append(lineStart..<index) }
                index += separatorLength
                lineStart = index
            }
            if bytes.count > lineStart { lines.append(lineStart..<bytes.count) }
        }
        for line in lines {
            body(data[(data.startIndex + line.lowerBound)..<(data.startIndex + line.upperBound)])
        }
    }

    /// Reduces one session file. Nil when it cannot be read.
    static func sessionUsage(at url: URL) -> SessionUsage? {
        guard let data = sessionJSONLData(at: url, maximumBytes: maxPrefixBytes) else { return nil }
        var reducer = MuseSessionUsageReducer(
            museSessionId: url.deletingLastPathComponent().lastPathComponent,
            logPath: url.path
        )
        forEachLine(in: data) { reducer.ingestLine(utf8: $0) }
        let snapshot = reducer.snapshot(rate: nil)
        return SessionUsage(
            model: snapshot.model,
            inputTokens: snapshot.inputTokens,
            outputTokens: snapshot.outputTokens,
            cacheReadInputTokens: snapshot.cacheReadInputTokens,
            reportedUsageCount: snapshot.usageIds.count,
            latestRecordedAt: snapshot.latestRecordedAt
        )
    }

}

