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
extension TelemetryParseCache {

    /// The cached records of a file, or nil when they are absent, the file
    /// has changed since it was cached, or they were cached as another type.
    ///
    /// The payload is decoded once; later lookups of the unchanged file
    /// return the same in-memory value.
    public func value<Value: Decodable>(
        _ type: Value.Type,
        provider: String,
        path: String,
        modifiedAt: Date,
        size: Int
    ) -> Value? {
        let key = Key(provider: provider, path: path)
        lock.lock()
        loadIfNeededLocked()
        guard let entry = entries[key], entry.matches(modifiedAt: modifiedAt, size: size) else {
            lock.unlock()
            return nil
        }
        if let decoded = entry.decoded as? Value {
            lock.unlock()
            return decoded
        }
        let payload = entry.payload
        lock.unlock()

        // Decoded outside the lock so one large payload does not stall
        // another provider's concurrent scan.
        guard let value = try? JSONDecoder().decode(Value.self, from: payload) else { return nil }
        lock.lock()
        if entries[key]?.payload == payload {
            entries[key]?.decoded = value
        }
        lock.unlock()
        return value
    }
    public func store<Value: Encodable>(
        _ value: Value,
        provider: String,
        path: String,
        modifiedAt: Date,
        size: Int
    ) {
        guard let payload = try? JSONEncoder().encode(value),
              // Each entry must stay on one line. JSONEncoder never emits a
              // raw newline without `.prettyPrinted`; this only guards that.
              !payload.contains(Self.newline),
              let identity = Self.encodedIdentity(
                provider: provider,
                path: path,
                modifiedAt: modifiedAt.timeIntervalSince1970,
                size: size
              ) else {
            return
        }

        let key = Key(provider: provider, path: path)
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        if let previous = entries[key] {
            liveByteCount -= previous.lineByteCount
        }
        let entry = Entry(
            modifiedAt: modifiedAt.timeIntervalSince1970,
            size: size,
            identity: identity,
            payload: payload,
            decoded: value
        )
        entries[key] = entry
        liveByteCount += entry.lineByteCount
        unsavedKeys.insert(key)
    }
    /// Drops entries whose file has vanished, then bounds the store to the
    /// newest `keepingNewest` files for that provider.
    ///
    /// Deliberately NOT keyed on "files in the current scan": a scan's file
    /// list shifts between refreshes (backfill walks different missing dates
    /// each time), so pruning against it would evict entries the next refresh
    /// still wants. The size bound targets the repeatedly-scanned working set —
    /// historical files are read once by backfill and then never again, so
    /// retaining them costs disk for no hit-rate.
    /// When the budget comes from a single account, only evict entries below
    /// that account's folder. Other accounts may not even be accessible now.
    public func prune(provider: String, keepingNewest maxEntries: Int, under root: URL? = nil) {
        let prefix = root.map { $0.path.hasSuffix("/") ? $0.path : $0.path + "/" }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()

        let manager = FileManager.default
        var mine = entries.filter { key, _ in
            key.provider == provider && (prefix.map { key.path.hasPrefix($0) } ?? true)
        }

        for key in mine.keys where !manager.fileExists(atPath: key.path) {
            removeLocked(key)
            mine.removeValue(forKey: key)
        }

        if mine.count > maxEntries {
            let doomed = mine
                .sorted { $0.value.modifiedAt > $1.value.modifiedAt }
                .dropFirst(maxEntries)
            for (key, _) in doomed {
                removeLocked(key)
            }
        }
    }
    /// Records the changes since the last call. Cheap no-op when nothing
    /// changed, so a steady-state refresh that parsed nothing writes nothing;
    /// otherwise it appends only the changed files' lines.
    public func persist() {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        guard !unsavedKeys.isEmpty || wantsRewrite, let url = cacheFileURL() else { return }

        if appendable, !wantsRewrite, fileByteCount(at: url) == fileByteCount {
            var appended = Data()
            for key in unsavedKeys {
                if let entry = entries[key] {
                    appendLine(for: entry, to: &appended)
                } else if let tombstone = Self.encodedIdentity(
                    provider: key.provider,
                    path: key.path,
                    modifiedAt: nil,
                    size: nil
                ) {
                    appended.append(tombstone)
                    appended.append(Self.newline)
                }
            }
            let grownByteCount = fileByteCount + appended.count
            let supersededByteCount = grownByteCount - liveByteCount
            if supersededByteCount <= max(liveByteCount, minimumCompactionSlack),
               append(appended, to: url) {
                fileByteCount = grownByteCount
                unsavedKeys.removeAll()
                return
            }
        }

        rewrite(to: url)
    }

    // MARK: - Disk
}
