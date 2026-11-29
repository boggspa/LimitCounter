import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.

// MARK: - CodexTelemetryProviderClient (extension)

extension CodexTelemetryProviderClient {

    /// Returns session JSONL files for dates that have NO events in the
    /// currently-persisted Codex snapshot, so we can fill the gap left
    /// by Codex CLI's short SQLite retention. Ordered newest-first so
    /// the most recently missed days backfill first.
    ///
    /// Why "missing dates" rather than always scanning everything: the
    /// 30-day session-file pool can be 7+ GB on heavy users. Reading
    /// all of it on every refresh is unworkable. But dates that already
    /// have events in the snapshot don't need re-scanning — their
    /// buckets are durably persisted by `SyncCoordinator`'s history
    /// merge. So after a one-shot backfill, this stays a no-op.
    func backfillSessionTelemetryURLs(in root: URL, now: Date) -> [CodexTelemetryFileInfo] {
        let sessionsRoot = root.lastPathComponent == "sessions"
            ? root
            : root.appendingPathComponent("sessions")
        guard isDirectory(sessionsRoot) else { return [] }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)

        // Days already covered by the persisted snapshot — those don't
        // need re-scanning. Coverage means TOKENS, not merely events: the
        // SQLite path contributes activity markers carrying `tokenCount: 0`,
        // so counting any event as coverage let a zero-token marker mark a day
        // as done and permanently suppress the backfill that would have found
        // that day's actual usage.
        let datesWithEvents = Set(
            previousEvents()
                .filter { ($0.tokens ?? 0) > 0 }
                .map { calendar.startOfDay(for: $0.timestamp) }
        )

        // Walk the 30-day window newest-first, collecting session files
        // for each missing day. Stop once we hit the per-fetch file
        // budget so a heavy backfill doesn't blow out the fetch timeout.
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = calendar
        dateFormatter.dateFormat = "yyyy/MM/dd"
        dateFormatter.timeZone = calendar.timeZone

        var collected: [CodexTelemetryFileInfo] = []

        for daysAgo in 0..<30 {
            guard collected.count < Self.maxBackfillFilesPerFetch,
                  let targetDate = calendar.date(byAdding: .day, value: -daysAgo, to: today) else {
                continue
            }
            if datesWithEvents.contains(targetDate) { continue }

            let folderPath = dateFormatter.string(from: targetDate)
            let folderURL = sessionsRoot.appendingPathComponent(folderPath)
            guard isDirectory(folderURL) else { continue }

            let folderContents = (try? fileManager.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            )) ?? []

            for url in folderContents where url.pathExtension == "jsonl" {
                if collected.count >= Self.maxBackfillFilesPerFetch { break }
                guard let values = try? url.resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
                ), values.isRegularFile == true else { continue }
                collected.append(
                    CodexTelemetryFileInfo(
                        url: url,
                        modificationDate: values.contentModificationDate ?? fileModificationDate(for: url),
                        fileSize: values.fileSize ?? fileSize(for: url)
                    )
                )
            }
        }

        return collected
    }
    func fileModificationDate(for url: URL) -> Date {
        (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
    }
    func fileSize(for url: URL) -> Int {
        guard let value = try? fileManager.attributesOfItem(atPath: url.path)[.size] else {
            return 0
        }
        if let size = value as? Int {
            return size
        }
        if let size = value as? NSNumber {
            return size.intValue
        }
        return 0
    }
    func isSessionTelemetryURL(_ url: URL) -> Bool {
        url.pathExtension == "jsonl" && url.pathComponents.contains("sessions")
    }
}
