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
    /// Size of the entry lines a rewrite would produce.
    static func encodedIdentity(
        provider: String,
        path: String,
        modifiedAt: Double?,
        size: Int?
    ) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try? encoder.encode(
            LineIdentity(provider: provider, path: path, modifiedAt: modifiedAt, size: size)
        )
    }
    func removeLocked(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        liveByteCount -= entry.lineByteCount
        unsavedKeys.insert(key)
    }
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
    func load(_ data: Data) {
        let lines = lineRanges(in: data)
        guard let headerRange = lines.first,
              let header = try? JSONDecoder().decode(FileHeader.self, from: data[headerRange]),
              // A cache written by a previous parser is discarded wholesale.
              header.version == Self.formatVersion else {
            return
        }

        let decoder = JSONDecoder()
        let isLegacyLayout = header.layout == nil
        // A crash mid-append leaves the last line torn: skip it, and never
        // append after it.
        let isTorn = data.last != Self.newline
        if isTorn { wantsRewrite = true }
        for range in lines.dropFirst().dropLast(isTorn ? 1 : 0) {
            let line = data[range]
            guard !line.isEmpty else { continue }
            if isLegacyLayout {
                guard let legacy = try? decoder.decode(LegacyEntry.self, from: line) else { continue }
                insertLoadedEntry(
                    key: Key(provider: legacy.provider, path: legacy.path),
                    modifiedAt: legacy.modifiedAt,
                    size: legacy.size,
                    payload: legacy.payload
                )
                continue
            }

            let tabIndex = line.firstIndex(of: Self.tab)
            guard let identity = try? decoder.decode(
                LineIdentity.self,
                from: line[line.startIndex..<(tabIndex ?? line.endIndex)]
            ) else {
                wantsRewrite = true
                continue
            }
            let key = Key(provider: identity.provider, path: identity.path)
            guard let tabIndex, let modifiedAt = identity.modifiedAt, let size = identity.size else {
                // A tombstone: a later line evicted this file's entry.
                if let evicted = entries.removeValue(forKey: key) {
                    liveByteCount -= evicted.lineByteCount
                }
                continue
            }
            insertLoadedEntry(
                key: key,
                modifiedAt: modifiedAt,
                size: size,
                identity: Data(line[line.startIndex..<tabIndex]),
                payload: Data(line[line.index(after: tabIndex)...])
            )
        }

        if isLegacyLayout {
            wantsRewrite = !entries.isEmpty
            return
        }
        fileByteCount = data.count
        appendable = !wantsRewrite
        if data.count - liveByteCount > max(liveByteCount, minimumCompactionSlack) {
            wantsRewrite = true
        }
    }
    func insertLoadedEntry(
        key: Key,
        modifiedAt: Double,
        size: Int,
        identity: Data? = nil,
        payload: Data
    ) {
        guard let identityData = identity ?? Self.encodedIdentity(
            provider: key.provider,
            path: key.path,
            modifiedAt: modifiedAt,
            size: size
        ) else { return }
        if let previous = entries[key] {
            liveByteCount -= previous.lineByteCount
        }
        let entry = Entry(
            modifiedAt: modifiedAt,
            size: size,
            identity: identityData,
            payload: payload,
            decoded: nil
        )
        entries[key] = entry
        liveByteCount += entry.lineByteCount
    }
    /// Byte ranges of the newline-separated lines, without their newlines. A
    /// trailing newline does not produce an extra empty line.
    func lineRanges(in data: Data) -> [Range<Data.Index>] {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return [] }
            var ranges: [Range<Data.Index>] = []
            var lineStart = 0
            while lineStart < buffer.count {
                let lineEnd = memchr(base + lineStart, Int32(Self.newline), buffer.count - lineStart)
                    .map { base.distance(to: UnsafeRawPointer($0)) } ?? buffer.count
                ranges.append((data.startIndex + lineStart)..<(data.startIndex + lineEnd))
                lineStart = lineEnd + 1
            }
            return ranges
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
