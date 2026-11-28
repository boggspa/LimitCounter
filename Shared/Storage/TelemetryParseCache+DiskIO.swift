import Foundation

/// Per-file cache of parsed telemetry, so a refresh only pays to parse files
/// that actually changed.
///
/// Provider scans re-read the same session logs on every refresh. Those files
/// are append-only and mostly cold, so parsing them repeatedly is the dominant
/// cost of a scan and the reason byte/file caps had to be set low enough to
/// hurt accuracy. Keying on `(provider, path, modifiedAt, size)` makes a
/// repeat scan near-free and lets those caps be set for correctness instead.
///
/// - Each provider stores its own `Codable` record type, so one cache serves
///   all of them. A payload is decoded at most once per process and the
///   decoded value stays in memory, so an unchanged file costs a dictionary
///   lookup on every later refresh rather than a JSON decode.
/// - On disk the cache is JSONL: a header line, then one
///   `identity<TAB>payload` line per file. `persist()` appends lines for the
///   files that changed, plus tombstones for evicted ones, and rewrites the
///   file only once superseded lines outweigh live ones. Rewriting the whole
///   store on every refresh cost more than the parsing it saved.
/// - All disk IO is best-effort. A missing or corrupt cache simply means a
///   full re-parse, never a wrong or missing usage surface.
///
/// **Bump `formatVersion` whenever a provider's parse output changes shape or
/// semantics.** Entries are keyed on file identity alone, so an unchanged file
/// would otherwise keep serving the previous parser's records indefinitely.

// MARK: - TelemetryParseCache (extension)

extension TelemetryParseCache {

    func appendLine(for entry: Entry, to data: inout Data) {
        data.append(entry.identity)
        data.append(Self.tab)
        data.append(entry.payload)
        data.append(Self.newline)
    }
    /// Appends with `O_APPEND`, so a write can never land on top of another
    /// writer's line, only after it.
    func append(_ data: Data, to url: URL) -> Bool {
        let descriptor = open(url.path, O_WRONLY | O_APPEND)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let complete = data.withUnsafeBytes { buffer -> Bool in
            guard var next = buffer.baseAddress else { return true }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(descriptor, next, remaining)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                next += written
                remaining -= written
            }
            return true
        }
        // A partial append leaves a torn line; only a rewrite recovers.
        if !complete { appendable = false }
        return complete
    }
    func rewrite(to url: URL) {
        var data = Data(capacity: max(0, liveByteCount) + 64)
        if let header = try? JSONEncoder().encode(
            FileHeader(version: Self.formatVersion, layout: Self.layoutVersion)
        ) {
            data.append(header)
            data.append(Self.newline)
        }
        for entry in entries.values {
            appendLine(for: entry, to: &data)
        }

        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        do {
            try data.write(to: url, options: .atomic)
            fileByteCount = data.count
            appendable = true
            if importedLegacyFile, let legacyURL = cacheFileURL(named: legacyFilename) {
                try? manager.removeItem(at: legacyURL)
                importedLegacyFile = false
            }
        } catch {
            appendable = false
        }
        // Like a failed append, a failed write is not retried until something
        // else changes, so a full disk cannot turn every refresh into a rewrite.
        unsavedKeys.removeAll()
        wantsRewrite = false
    }
    func fileByteCount(at url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }
    func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true

        if let url = cacheFileURL(),
           let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            load(data)
        } else if let legacyURL = cacheFileURL(named: legacyFilename),
                  let data = try? Data(contentsOf: legacyURL, options: .mappedIfSafe) {
            load(data)
            importedLegacyFile = true
            wantsRewrite = !entries.isEmpty
        }
    }
    func cacheFileURL() -> URL? {
        cacheFileURL(named: filename)
    }

    func cacheFileURL(named name: String?) -> URL? {
        guard let name else { return nil }
        if let directoryOverride {
            return directoryOverride.appendingPathComponent(name)
        }
        let manager = FileManager.default
        if let container = manager.containerURL(
            forSecurityApplicationGroupIdentifier: UsageRefreshCadence.appGroupID
        ) {
            return container.appendingPathComponent(name)
        }
        guard let caches = try? manager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else {
            return nil
        }
        return caches
            .appendingPathComponent("LLMUsageCounter", isDirectory: true)
            .appendingPathComponent(name)
    }
}
