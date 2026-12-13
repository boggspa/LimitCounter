import Foundation
import LocalAuthentication
import Security

private enum TestError: Error, CustomStringConvertible {
    case failure(String)

    var description: String {
        switch self {
        case .failure(let message):
            return message
        }
    }
}

private func expect(_ condition: Bool, _ label: String) throws {
    guard condition else {
        throw TestError.failure(label)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
    guard actual == expected else {
        throw TestError.failure("\(label): expected \(expected), got \(actual)")
    }
}

private func makeDate(_ value: String) -> Date {
    ISO8601DateFormatter().date(from: value)!
}

private func isolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = "ClaudeUsageTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
}

private func utcCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}

private func claudeOAuthDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: string) { return date }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unparseable date: \(string)")
    }
    return decoder
}

private func testClaudeHeatmapBucketingRetainsFullWindow() throws {
    let calendar = utcCalendar()
    let now = makeDate("2026-05-16T23:59:00Z")
    var records: [ClaudeUsageRecord] = []

    for dayOffset in 0..<35 {
        let day = calendar.date(byAdding: .day, value: -dayOffset, to: calendar.startOfDay(for: now))!
        for row in 0..<12 {
            let bucketStart = calendar.date(byAdding: .hour, value: row * 2, to: day)!
            for repeatIndex in 0..<3 {
                records.append(
                    ClaudeUsageRecord(
                        timestamp: bucketStart.addingTimeInterval(Double(repeatIndex * 60)),
                        tokens: Double(repeatIndex + 1)
                    )
                )
            }
        }
    }

    let oldDay = calendar.date(byAdding: .day, value: -36, to: calendar.startOfDay(for: now))!
    records.append(ClaudeUsageRecord(timestamp: oldDay, tokens: 999))

    let events = ClaudeHeatmapEventBucketer.events(from: records, now: now, calendar: calendar)

    try expect(records.count > 1_000, "fixture should exceed old raw-event cap")
    try expectEqual(events.count, 35 * 12, "bucket count")
    try expect(events.allSatisfy { $0.type == .bucket }, "all events are heatmap buckets")
    try expect(events.allSatisfy { $0.model == "Claude" }, "all events retain Claude model")
    try expect(events.allSatisfy { ($0.tokens ?? 0) == 6 }, "bucket token totals are summed")

    let oldestExpectedDay = calendar.date(byAdding: .day, value: -34, to: calendar.startOfDay(for: now))!
    try expectEqual(events.map(\.timestamp).min(), oldestExpectedDay, "oldest retained bucket")
}

private func testClaudeLocalSnapshotCountsForksOnceAcrossWindowsAndBuckets() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("claude-fold-\(UUID().uuidString)", isDirectory: true)
    let projects = root.appendingPathComponent("projects", isDirectory: true)
    try manager.createDirectory(at: projects, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }

    let latest = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 7200)
    let formatter = ISO8601DateFormatter()
    func row(_ call: String, daysAgo: Int, tokens: Int) -> String {
        let date = formatter.string(from: latest.addingTimeInterval(-Double(daysAgo) * 86_400))
        return #"{"timestamp":"\#(date)","requestId":"\#(call)","message":{"id":"m","usage":{"input_tokens":\#(tokens)}}}"#
    }
    let newest = projects.appendingPathComponent("resumed.jsonl")
    let original = projects.appendingPathComponent("original.jsonl")
    try [
        row("shared", daysAgo: 2, tokens: 11),
        row("new-a", daysAgo: 0, tokens: 2),
        row("new-b", daysAgo: 0, tokens: 5).replacingOccurrences(of: "Z\"", with: ".125Z\""),
        row("archived", daysAgo: 37, tokens: 100)
    ].joined(separator: "\n").write(to: newest, atomically: true, encoding: .utf8)
    try [
        row("shared", daysAgo: 2, tokens: 11),
        row("week", daysAgo: 2, tokens: 13),
        row("month", daysAgo: 9, tokens: 17),
        row("heatmap", daysAgo: 32, tokens: 19)
    ].joined(separator: "\n").write(to: original, atomically: true, encoding: .utf8)
    try manager.setAttributes([.modificationDate: latest.addingTimeInterval(-60)], ofItemAtPath: original.path)

    let reader = ClaudeCodeLocalStateReader(fileManager: manager)
    for _ in 0..<2 {
        let snapshot = try reader.loadSnapshot(rootURL: root)
        try expectEqual(snapshot.windows.first { $0.windowKind == .session }?.used, 118, "entire newest session, even before heatmap retention")
        try expectEqual(snapshot.windows.first { $0.windowKind == .weekly }?.used, 31, "weekly estimate counts forked calls once")
        try expectEqual(snapshot.stats.prefix(3).map(\.value), [7, 31, 48], "one-day, seven-day and thirty-day totals")
        try expectEqual(snapshot.events.compactMap(\.tokens), [7, 24, 17, 19], "two-hour buckets in descending order over 35 days")
        try expectEqual(snapshot.fetchedAt, latest.addingTimeInterval(0.125), "most recent activity preserves fractional seconds")
    }
}

private func testClaudeScanLeavesOtherProfilesCachedWhenOffline() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("claude-profiles-\(UUID().uuidString)", isDirectory: true)
    let first = root.appendingPathComponent("first", isDirectory: true)
    let second = root.appendingPathComponent("second", isDirectory: true)
    try manager.createDirectory(at: first, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    try manager.createDirectory(at: second, withIntermediateDirectories: true)
    let row = #"{"timestamp":"2026-05-16T00:00:00Z","usage":{"output_tokens":7}}"#
    let file = first.appendingPathComponent("session.jsonl")
    try row.write(to: file, atomically: true, encoding: .utf8)
    try row.write(to: second.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
    let expired = second.appendingPathComponent("removed.jsonl")
    try row.write(to: expired, atomically: true, encoding: .utf8)
    let reader = ClaudeCodeLocalStateReader(fileManager: manager)
    _ = try reader.loadSnapshot(rootURL: first)
    _ = try reader.loadSnapshot(rootURL: second)
    guard let offlineFile = reader.discoverTranscriptURLs(in: first).first,
          let removedFile = reader.discoverTranscriptURLs(in: second).first(where: { $0.url.lastPathComponent == expired.lastPathComponent }) else {
        throw TestError.failure("missing fixture transcript")
    }
    func cached(_ info: ClaudeTranscriptInfo) -> [Double]? {
        TelemetryParseCache.shared.value(
            [ClaudeUsageRecord].self, provider: ClaudeCodeLocalStateReader.parseCacheProvider,
            path: info.url.path, modifiedAt: info.modificationDate, size: row.utf8.count
        )?.map(\.tokens)
    }
    try expectEqual(cached(offlineFile), [7], "the first profile has cached records before going offline")
    try expectEqual(cached(removedFile), [7], "the second profile has cached records before removal")
    try manager.moveItem(at: first, to: root.appendingPathComponent("offline"))
    try manager.removeItem(at: expired)
    _ = try reader.loadSnapshot(rootURL: second)
    try expectEqual(cached(offlineFile), [7], "a scan of another profile cannot evict an offline profile's records")
    try expectEqual(cached(removedFile), nil, "the active profile still prunes deleted transcripts")
}

private func testClaudeFableWindowWithoutResetStillDisplays() throws {
    let window = ClaudeOAuthModelWindowMapper.quotaWindow(
        label: "Fable",
        subtitle: "Fable 7-day rolling window",
        from: ClaudeOAuthWindow(utilization: 0, resetAt: nil)
    )

    try expect(window != nil, "Fable utilization should create window without reset")
    try expectEqual(window?.label, "Fable", "Fable label")
    try expectEqual(window?.used, 0, "Fable utilization")
    try expectEqual(window?.resetDate, nil, "Fable reset remains nil")
}

private func testClaudeMissingFableWindowDoesNotDisplay() throws {
    try expect(
        ClaudeOAuthModelWindowMapper.quotaWindow(
            label: "Fable",
            subtitle: "Fable 7-day rolling window",
            from: nil
        ) == nil,
        "missing Fable response should not create window"
    )

    try expect(
        ClaudeOAuthModelWindowMapper.quotaWindow(
            label: "Fable",
            subtitle: "Fable 7-day rolling window",
            from: ClaudeOAuthWindow(utilization: nil, resetAt: nil)
        ) == nil,
        "Fable response without utilization should not create window"
    )
}

private func testClaudeFableWindowFromWeeklyScopedLimit() throws {
    let reset = makeDate("2026-07-07T07:00:00Z")
    let limit = ClaudeOAuthLimit(
        group: "weekly",
        kind: "weekly_scoped",
        percent: 0,
        resetAt: reset,
        scope: nil
    )

    let window = ClaudeOAuthModelWindowMapper.fableQuotaWindow(from: limit.oauthWindow)

    try expect(limit.isFableWeeklyLimit, "weekly_scoped Claude limit should map to Fable")
    try expect(window != nil, "Fable limit should create a quota window")
    try expectEqual(window?.label, "🪐 Fable", "Fable scoped label")
    try expectEqual(window?.used, 0, "Fable scoped utilization")
    try expectEqual(window?.resetDate, reset, "Fable scoped reset")
    try expectEqual(window?.subtitle, "You haven't used Fable yet", "Fable zero-use subtitle")
}

private func testClaudeUsageResponseBuildsFableFromLimits() throws {
    let payload = """
    {
      "seven_day_sonnet": { "utilization": 88.0 },
      "limits": [
        {
          "group": "weekly",
          "kind": "weekly_all",
          "percent": 49,
          "resets_at": "2026-07-07T07:00:00.000000+00:00"
        },
        {
          "group": "weekly",
          "kind": "weekly_scoped",
          "percent": 0,
          "resets_at": "2026-07-07T06:59:59.516637+00:00",
          "scope": { "label": "Fable" }
        }
      ]
    }
    """

    let usage = try claudeOAuthDecoder().decode(ClaudeOAuthUsageResponse.self, from: Data(payload.utf8))
    let fable = usage.fableWeeklyWindow

    try expectEqual(fable?.utilization, 0, "Fable should prefer weekly_scoped limits entry over legacy Sonnet")
    let expectedReset = makeDate("2026-07-07T06:59:59Z").addingTimeInterval(0.516637)
    try expect(
        fable?.resetAt.map { abs($0.timeIntervalSince(expectedReset)) < 0.001 } == true,
        "Fable scoped reset should decode"
    )
}

private func testClaudeOpusWindowUsesSameRule() throws {
    let reset = makeDate("2026-05-20T00:00:00Z")
    let window = ClaudeOAuthModelWindowMapper.quotaWindow(
        label: "Opus",
        subtitle: "Opus 7-day rolling window",
        from: ClaudeOAuthWindow(utilization: 12.5, resetAt: reset)
    )

    try expect(window != nil, "Opus utilization should create window")
    try expectEqual(window?.label, "Opus", "Opus label")
    try expectEqual(window?.used, 12.5, "Opus utilization")
    try expectEqual(window?.resetDate, reset, "Opus reset")
}

private func testClaudeProfileResolvesLiveMax20Plan() throws {
    let payload = """
    {
      "organization": {
        "organization_type": "claude_max",
        "rate_limit_tier": "default_claude_max_20x"
      }
    }
    """

    let profile = try JSONDecoder().decode(ClaudeOAuthProfileResponse.self, from: Data(payload.utf8))

    try expectEqual(profile.planInfo?.displayName, "Max x20", "live profile plan")
    try expectEqual(profile.planInfo?.isMax, true, "live profile Max gate")
}

private func testClaudePlanResolverRetainsCredentialFallback() throws {
    let plan = ClaudePlanResolver.resolve(
        subscriptionType: "max",
        rateLimitTier: "default_claude_max_5x"
    )

    try expectEqual(plan?.displayName, "Max x5", "credential fallback plan")
}

private func testClaudeQuotaPlanStaysWithTheSelectedCredential() throws {
    let first = ClaudeQuotaCredential(makeClaudeCredential(accessToken: "first"))
    let payload = Data(#"{"claudeAiOauth":{"accessToken":"second","subscriptionType":"pro"}}"#.utf8)
    guard let second = ClaudeKeychainStore.credentials(fromKeychainPayloadData: payload) else {
        throw TestError.failure("invalid fixture sign-in")
    }
    let recovered = ClaudeQuotaCredential(second)
    try expectEqual(first.accessToken, "first", "initial sign-in")
    try expectEqual(first.plan?.displayName, "Max x20", "the first quota fetch keeps its own plan")
    try expectEqual(recovered.accessToken, "second", "replacement sign-in")
    try expectEqual(recovered.plan?.displayName, "Pro", "a retry uses the replacement sign-in's plan")
    try expectEqual(ClaudeQuotaCredential(accessToken: "pasted").plan, nil, "a token without metadata uses the profile endpoint")
}

private func testClaudeOAuthCacheFreshReadsDoNotSlideTTL() throws {
    let storage = isolatedDefaults()
    defer { storage.defaults.removePersistentDomain(forName: storage.suiteName) }

    let cache = ClaudeOAuthResponseCache(
        freshTTL: 10,
        staleTTL: 60,
        diskMaxAge: 60,
        defaults: storage.defaults,
        legacySnapshotLoader: { nil }
    )
    let now = makeDate("2026-05-16T00:00:00Z")
    let snapshot = QuotaSnapshot(
        providerID: .claude,
        displayName: "Claude Code",
        planName: "Max x5",
        windows: [
            QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: 12,
                total: 100,
                unit: "%"
            )
        ],
        fetchedAt: now
    )

    cache.store(snapshot, now: now)

    try expect(
        cache.fresh(now: now.addingTimeInterval(5)) != nil,
        "cache should be fresh inside TTL"
    )
    try expect(
        cache.fresh(now: now.addingTimeInterval(11)) == nil,
        "cache read should not extend TTL"
    )
}

private func testClaudeOAuthCacheRejectsTranscriptSnapshots() throws {
    let storage = isolatedDefaults()
    defer { storage.defaults.removePersistentDomain(forName: storage.suiteName) }

    let now = makeDate("2026-08-16T00:00:00Z")
    let localSnapshot = QuotaSnapshot(
        providerID: .claude,
        displayName: "Claude Code",
        windows: [
            QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: 91_214_868,
                unit: "tok",
                subtitle: "Local Claude Code transcript"
            ),
            QuotaWindow(
                label: "Weekly",
                windowKind: .weekly,
                used: 2_306_975_133,
                unit: "tok",
                subtitle: "Aggregated local Claude Code usage"
            )
        ],
        fetchedAt: now
    )
    let cache = ClaudeOAuthResponseCache(
        freshTTL: 10,
        staleTTL: 60,
        diskMaxAge: 60,
        defaults: storage.defaults,
        legacySnapshotLoader: { localSnapshot }
    )

    cache.store(localSnapshot, now: now)

    try expect(
        !ClaudeOAuthResponseCache.isOAuthQuotaSnapshot(localSnapshot),
        "local transcript totals must not be classified as OAuth quota"
    )
    try expect(cache.fresh(now: now) == nil, "local transcript totals must not enter memory cache")
    try expect(
        cache.staleFallback(now: now.addingTimeInterval(1)) == nil,
        "local transcript totals must not enter disk fallback"
    )
}

private func testClaudeOAuthCachePersistsQuotaOnlyAcrossInstances() throws {
    let storage = isolatedDefaults()
    defer { storage.defaults.removePersistentDomain(forName: storage.suiteName) }

    let now = makeDate("2026-08-16T00:00:00Z")
    let event = UsageEvent(
        timestamp: now.addingTimeInterval(-300),
        tokens: 42,
        model: "Claude",
        type: .bucket
    )
    let oauthSnapshot = QuotaSnapshot(
        providerID: .claude,
        displayName: "Claude Code",
        planName: "Max x20",
        windows: [
            QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: 6,
                total: 100,
                resetDate: now.addingTimeInterval(3_600),
                unit: "%"
            ),
            QuotaWindow(
                label: "Weekly",
                windowKind: .weekly,
                used: 80,
                total: 100,
                resetDate: now.addingTimeInterval(2 * 24 * 60 * 60),
                unit: "%"
            )
        ],
        events: [event],
        fetchedAt: now
    )
    let firstCache = ClaudeOAuthResponseCache(
        freshTTL: 10,
        staleTTL: 60,
        diskMaxAge: 120,
        defaults: storage.defaults,
        legacySnapshotLoader: { nil }
    )
    firstCache.store(oauthSnapshot, now: now)

    let relaunchedCache = ClaudeOAuthResponseCache(
        freshTTL: 10,
        staleTTL: 60,
        diskMaxAge: 120,
        defaults: storage.defaults,
        legacySnapshotLoader: { nil }
    )
    let restored = relaunchedCache.staleFallback(now: now.addingTimeInterval(30))

    try expect(
        ClaudeOAuthResponseCache.isOAuthQuotaSnapshot(oauthSnapshot),
        "percentage windows with explicit limits should be classified as OAuth quota"
    )
    try expectEqual(restored?.planName, "Max x20", "persisted OAuth plan")
    try expectEqual(restored?.windows, oauthSnapshot.windows, "persisted OAuth windows")
    try expectEqual(restored?.events.count, 0, "dedicated OAuth persistence should strip local events")
}

private func testClaudeCodeKeychainFallbackIsOptIn() throws {
    try expect(
        !ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(in: nil),
        "missing Claude credentials should not enable Claude Code keychain fallback"
    )
    try expect(
        !ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(
            in: ProviderCredential(extraFields: ["unrelated": "true"])
        ),
        "unrelated fields should not enable Claude Code keychain fallback"
    )
    try expect(
        ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(
            in: ProviderCredential(extraFields: [ClaudeOAuthCredentialPolicy.keychainAccessEnabledKey: "true"])
        ),
        "explicit true should enable Claude Code keychain fallback"
    )

    var extraFields = [ClaudeOAuthCredentialPolicy.keychainAccessEnabledKey: "true"]
    ClaudeOAuthCredentialPolicy.setClaudeCodeKeychainFallbackEnabled(false, in: &extraFields)
    try expectEqual(extraFields[ClaudeOAuthCredentialPolicy.keychainAccessEnabledKey], nil, "disabled Claude Code keychain fallback flag should not be persisted")

    try expect(
        ClaudeOAuthCredentialPolicy.allowsClaudeCodeKeychainAccess(enabled: true, userInitiated: false),
        "opted-in background refresh can reuse an existing Keychain grant"
    )
    try expect(
        !ClaudeOAuthCredentialPolicy.allowsClaudeCodeKeychainAccess(enabled: false, userInitiated: true),
        "manual refresh must still respect the opt-in setting"
    )
    try expect(
        ClaudeOAuthCredentialPolicy.allowsClaudeCodeKeychainAccess(enabled: true, userInitiated: true),
        "an opted-in manual refresh may recover from Claude Code's keychain item"
    )

    guard let backgroundBudget = ClaudeOAuthCredentialPolicy.makeClaudeCodeKeychainReadBudget(
            enabled: true,
            userInitiated: false
        ) else {
        throw TestError.failure("background recovery needs a silent read budget")
    }
    try expect(!backgroundBudget.allowsInteraction, "background recovery cannot prompt")
    try expect(backgroundBudget.claimRead(), "silent recovery gets one read")
    try expect(!backgroundBudget.claimRead(), "silent recovery cannot loop")
    try expect(
        !ProviderFetchError.rateLimited.shouldRecoverClaudeOAuthFromKeychain,
        "rate limiting must not trigger Keychain authorization or token recovery"
    )
    guard let manualRefreshBudget = ClaudeOAuthCredentialPolicy.makeClaudeCodeKeychainReadBudget(
        enabled: true,
        userInitiated: true
    ) else {
        throw TestError.failure("opted-in manual refresh should receive a Claude Code keychain read budget")
    }
    try expect(manualRefreshBudget.allowsInteraction, "manual recovery may authorize access")
    try expect(
        manualRefreshBudget.claimRead(),
        "the first Claude Code keychain read in a manual refresh should be allowed"
    )
    try expect(
        !manualRefreshBudget.claimRead(),
        "a refresh cycle must never read Claude Code's keychain item more than once"
    )
}

private func testClaudeJSONLReaderStreamsAcrossChunkBoundaries() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("claude-jsonl-reader-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let url = directory.appendingPathComponent("session.jsonl")
    let padding = String(repeating: "x", count: 3 * 4096 + 91)
    let payload = [
        #"{"timestamp":"2026-05-16T01:00:00Z","message":{"content":"\#(padding)"}}"#,
        """
        {"timestamp":"2026-05-16T00:00:00Z","requestId":"r1","message":{"id":"m1","content":"\(padding)","usage":{"input_tokens":10,"output_tokens":5}}}
        """,
        """
        {"timestamp":"2026-05-16T00:00:01Z","requestId":"r1","message":{"id":"m1","usage":{"input_tokens":10,"output_tokens":5}}}
        """,
        #"{"usage": "noise", "timestamp":"2026-05-16T00:00:02Z"}"#,
        #"{"usage":{"input_tokens":0},"timestamp":"2026-05-16T00:00:03Z"}"#,
        #"{"text":"\#(padding)","timestamp":"2026-05-16T02:00:00Z","us\u0061ge":{"input_tokens":2,"cache_read_input_tokens":3}}"#
    ].joined(separator: "\n")
    try payload.write(to: url, atomically: true, encoding: .utf8)

    let formatter = ISO8601DateFormatter()
    var timestampCount = 0
    let records = try ClaudeJSONLUsageRecordReader.readUsageRecords(
        from: url,
        chunkSize: 4096,
        parseTimestamp: { value in
            timestampCount += 1
            return value.flatMap(formatter.date(from:))
        }
    )

    try expectEqual(timestampCount, 3, "only positive usage rows need date parsing")
    try expectEqual(records.count, 2, "duplicate lines should be deduped")
    try expectEqual(records[0].tokens, 15, "nested usage token total")
    try expectEqual(records[1].tokens, 5, "top-level usage token total")
    try expectEqual(records[1].timestamp, makeDate("2026-05-16T02:00:00Z"), "final unterminated line is parsed")
}

private func testClaudeJSONLReaderBoundsOversizedTranscriptsToTail() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("claude-jsonl-tail-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let url = directory.appendingPathComponent("oversized.jsonl")
    let oldRecord = #"{"timestamp":"2026-05-01T00:00:00Z","usage":{"input_tokens":99}}"#
    let recentRecord = #"{"timestamp":"2026-05-16T04:00:00Z","usage":{"output_tokens":7}}"#
    let payload = oldRecord + "\n" + String(repeating: "x", count: 16_384) + "\n" + recentRecord
    try payload.write(to: url, atomically: true, encoding: .utf8)

    let formatter = ISO8601DateFormatter()
    let records = try ClaudeJSONLUsageRecordReader.readUsageRecords(
        from: url,
        chunkSize: 4096,
        maxBytes: 12_288,
        parseTimestamp: { value in value.flatMap(formatter.date(from:)) }
    )

    try expectEqual(records.count, 1, "bounded reader should parse only complete records in the tail")
    try expectEqual(records[0].tokens, 7, "bounded reader should retain the latest usage record")
    try expectEqual(records[0].timestamp, makeDate("2026-05-16T04:00:00Z"), "bounded reader latest timestamp")

    let exactTail = try ClaudeJSONLUsageRecordReader.readUsageRecords(
        from: url,
        maxBytes: recentRecord.utf8.count,
        parseTimestamp: { $0.flatMap(formatter.date(from:)) }
    )
    try expectEqual(exactTail.map(\.tokens), [7], "the tail starts on a complete usage row")
}

private func testClaudeHeatmapHistoryPreservesUnscannedBuckets() throws {
    let now = makeDate("2026-05-16T12:00:00Z")
    let preservedTimestamp = makeDate("2026-05-15T02:00:00Z")
    let newTimestamp = makeDate("2026-05-16T04:00:00Z")
    let previous = [
        UsageEvent(timestamp: preservedTimestamp, tokens: 20, model: "Claude", type: .bucket)
    ]
    let current = [
        UsageEvent(timestamp: preservedTimestamp, tokens: 5, model: "Claude", type: .bucket),
        UsageEvent(timestamp: newTimestamp, tokens: 8, model: "Claude", type: .bucket)
    ]

    let merged = ClaudeHeatmapEventHistory.merged(current: current, previous: previous, now: now)

    try expectEqual(merged.count, 2, "history merge should retain unscanned buckets")
    try expectEqual(
        merged.first { $0.timestamp == preservedTimestamp }?.tokens,
        20,
        "partial tail scans should not reduce a previously complete bucket"
    )
    try expectEqual(
        merged.first { $0.timestamp == newTimestamp }?.tokens,
        8,
        "new buckets should be added"
    )
}

// MARK: - AGBench event merging

/// TaskWraith drives the `claude` CLI, so a run it records is the same run the
/// transcript scan already bucketed. Concatenating the two lists counted that
/// usage twice.
private func testClaudeAGBenchRunsDoNotDoubleCountTranscriptUsage() throws {
    let now = makeDate("2026-05-16T12:00:00Z")
    let bucketStart = makeDate("2026-05-16T04:00:00Z")
    let transcriptBuckets = [
        UsageEvent(timestamp: bucketStart, tokens: 1_000, model: "Claude", type: .bucket)
    ]
    // The same run, as TaskWraith reports it: two raw per-run rows inside that
    // bucket, together no larger than what the transcript already saw.
    let agbenchEvents = [
        UsageEvent(timestamp: bucketStart.addingTimeInterval(60), tokens: 400, model: "claude-opus-5"),
        UsageEvent(timestamp: bucketStart.addingTimeInterval(120), tokens: 300, model: "claude-opus-5")
    ]

    let merged = ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: transcriptBuckets, now: now, calendar: utcCalendar())

    try expectEqual(merged.count, 1, "AGBench rows fold into the existing bucket")
    try expectEqual(merged[0].tokens, 1_000, "transcript total wins; runs are not added on top")
    try expect(merged.allSatisfy { $0.type == .bucket }, "no raw per-run events survive the merge")
}

/// A run whose temporary workspace was cleaned up leaves no transcript, so
/// TaskWraith is the only remaining record of it and must still count.
private func testClaudeAGBenchRecoversRunsMissingFromTranscripts() throws {
    let now = makeDate("2026-05-16T12:00:00Z")
    let scannedBucket = makeDate("2026-05-16T04:00:00Z")
    let unscannedBucket = makeDate("2026-05-16T08:00:00Z")
    let transcriptBuckets = [
        UsageEvent(timestamp: scannedBucket, tokens: 1_000, model: "Claude", type: .bucket)
    ]
    let agbenchEvents = [
        UsageEvent(timestamp: unscannedBucket.addingTimeInterval(30), tokens: 250, model: "claude-opus-5")
    ]

    let merged = ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: transcriptBuckets, now: now, calendar: utcCalendar())

    try expectEqual(merged.count, 2, "a bucket the transcript scan never saw is added")
    try expectEqual(
        merged.first { $0.timestamp == unscannedBucket }?.tokens,
        250,
        "AGBench-only usage is preserved"
    )
}

/// The regression that inflated the 30-day total to 187B: every refresh
/// appended the same AGBench rows again, and because `UsageEvent` mints a fresh
/// `id` per construction nothing ever recognised them as repeats.
private func testClaudeAGBenchMergeIsIdempotentAcrossRefreshes() throws {
    let now = makeDate("2026-05-16T12:00:00Z")
    let bucketStart = makeDate("2026-05-16T04:00:00Z")
    let agbenchEvents = [
        UsageEvent(timestamp: bucketStart.addingTimeInterval(60), tokens: 400, model: "claude-opus-5")
    ]

    var events: [UsageEvent] = []
    for _ in 0..<44 {
        // Each refresh re-reads usage.json, so the rows arrive as brand-new
        // values with brand-new ids every time.
        let reread = agbenchEvents.map {
            UsageEvent(timestamp: $0.timestamp, tokens: $0.tokens, model: $0.model, type: $0.type)
        }
        events = ClaudeHeatmapEventHistory.mergingAGBench(reread, into: events, now: now, calendar: utcCalendar())
    }

    try expectEqual(events.count, 1, "44 refreshes must not grow the event list")
    try expectEqual(events[0].tokens, 400, "44 refreshes must not multiply the token total")
}

// MARK: - Cross-snapshot event de-duplication

/// `codexTelemetry` republishes the `openai` snapshot's Codex events verbatim,
/// sharing their ids.
private func testDeduplicatorCollapsesEventsSharedAcrossProviders() throws {
    let shared = UsageEvent(timestamp: makeDate("2026-05-16T04:00:00Z"), tokens: 500, model: "Codex", type: .telemetry)
    let snapshots = [
        QuotaSnapshot(providerID: .openai, displayName: "OpenAI", events: [shared]),
        QuotaSnapshot(providerID: .codexTelemetry, displayName: "Codex", events: [shared])
    ]

    let events = UsageEventDeduplicator.flatten(snapshots)

    try expectEqual(events.count, 1, "the same event under two providers counts once")
    try expectEqual(events.map(\.tokens).compactMap { $0 }.reduce(0, +), 500, "token total is not doubled")
}

/// The id-based filter cannot see content repeats, because every copy carries a
/// fresh `id`. Claude had reached 44 copies of each run this way; Kimi, OpenAI
/// and Meta were accumulating the same way more slowly.
private func testDeduplicatorCollapsesContentRepeatsWithinAProvider() throws {
    let timestamp = makeDate("2026-05-16T04:00:00Z")
    let copies = (0..<44).map { _ in
        UsageEvent(timestamp: timestamp, tokens: 1_000, model: "claude-opus-5")
    }
    let snapshots = [QuotaSnapshot(providerID: .claude, displayName: "Claude", events: copies)]

    let events = UsageEventDeduplicator.flatten(snapshots)

    try expectEqual(events.count, 1, "44 content-identical copies count once")
    try expectEqual(events[0].tokens, 1_000, "token total reflects one run, not 44")
}

/// The content key must not reach across providers: two providers genuinely
/// billing the same amount in the same second are two real events.
private func testDeduplicatorKeepsMatchingEventsFromDifferentProviders() throws {
    let timestamp = makeDate("2026-05-16T04:00:00Z")
    let snapshots = [
        QuotaSnapshot(
            providerID: .grok,
            displayName: "Grok",
            events: [UsageEvent(timestamp: timestamp, tokens: 100, model: "grok")]
        ),
        QuotaSnapshot(
            providerID: .deepseek,
            displayName: "DeepSeek",
            events: [UsageEvent(timestamp: timestamp, tokens: 100, model: "grok")]
        )
    ]

    let events = UsageEventDeduplicator.flatten(snapshots)

    try expectEqual(events.count, 2, "identical payloads from two providers both count")
    try expectEqual(events.compactMap(\.tokens).reduce(0, +), 200, "neither provider is swallowed")
}

/// Distinct usage inside one provider must survive: same second, different
/// totals.
private func testDeduplicatorKeepsDistinctEventsInTheSameSecond() throws {
    let timestamp = makeDate("2026-05-16T04:00:00Z")
    let snapshots = [
        QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude",
            events: [
                UsageEvent(timestamp: timestamp, tokens: 100, model: "claude-opus-5"),
                UsageEvent(timestamp: timestamp, tokens: 250, model: "claude-opus-5")
            ]
        )
    ]

    let events = UsageEventDeduplicator.flatten(snapshots)

    try expectEqual(events.count, 2, "different token totals are different events")
    try expectEqual(events.compactMap(\.tokens).reduce(0, +), 350, "both are counted")
}

// MARK: - OAuth credential renewal

private func makeClaudeCredential(
    accessToken: String = "access-1",
    refreshToken: String? = "refresh-1",
    expiresInHours: Double = 8
) -> ClaudeOAuthCredentials {
    let expiry = Date().addingTimeInterval(expiresInHours * 3600).timeIntervalSince1970 * 1000
    var raw: [String: Any] = [
        "accessToken": accessToken,
        "expiresAt": NSNumber(value: Int64(expiry)),
        "scopes": ["user:profile", "user:inference"],
        "subscriptionType": "max",
        "rateLimitTier": "default_claude_max_20x"
    ]
    if let refreshToken { raw["refreshToken"] = refreshToken }
    return ClaudeOAuthCredentials(
        accessToken: accessToken,
        refreshToken: refreshToken,
        expiresAtMillis: expiry,
        scopes: ["user:profile", "user:inference"],
        rawOAuthDict: raw
    )
}

private func testClaudeRefreshGrantAdoptsRotatedToken() throws {
    let base = makeClaudeCredential(expiresInHours: 0.2)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let body = """
    {"access_token":"access-2","refresh_token":"refresh-2","expires_in":28800,
     "scope":"user:profile user:inference user:sessions:claude_code"}
    """.data(using: .utf8)!

    let renewed = try ClaudeOAuthRefreshClient.credentials(
        fromRefreshResponse: body,
        status: 200,
        base: base,
        now: now
    )

    try expectEqual(renewed.accessToken, "access-2", "adopts the new access token")
    try expectEqual(renewed.refreshToken, "refresh-2", "adopts a rotated refresh token")
    try expectEqual(renewed.expiresAt, now.addingTimeInterval(28800), "expiry comes from expires_in")
    try expect(renewed.scopes.contains("user:profile"), "keeps the scope /api/oauth/usage needs")

    // The credential is written back into Claude Code's own keychain item, so
    // every field the CLI stored has to survive the round trip.
    try expectEqual(renewed.rawOAuthDict["subscriptionType"] as? String, "max", "preserves subscriptionType")
    try expectEqual(renewed.rawOAuthDict["rateLimitTier"] as? String, "default_claude_max_20x", "preserves rateLimitTier")
    try expectEqual(renewed.rawOAuthDict["refreshToken"] as? String, "refresh-2", "raw dict carries the rotated token")
    try expectEqual(
        (renewed.rawOAuthDict["expiresAt"] as? NSNumber)?.int64Value,
        Int64(now.addingTimeInterval(28800).timeIntervalSince1970 * 1000),
        "raw dict stores millisecond expiry like the CLI does"
    )
}

private func testClaudeRefreshGrantKeepsTokenWhenServerDoesNotRotate() throws {
    let base = makeClaudeCredential()
    let body = #"{"access_token":"access-2","expires_in":28800}"#.data(using: .utf8)!
    let renewed = try ClaudeOAuthRefreshClient.credentials(
        fromRefreshResponse: body,
        status: 200,
        base: base
    )
    try expectEqual(renewed.refreshToken, "refresh-1", "an omitted refresh_token means the old one still works")
    try expect(renewed.scopes.contains("user:profile"), "falls back to the stored scopes")
}

private func testClaudeRefreshFailuresAreClassified() throws {
    let base = makeClaudeCredential()
    for status in [400, 401, 403] {
        do {
            _ = try ClaudeOAuthRefreshClient.credentials(
                fromRefreshResponse: Data(), status: status, base: base
            )
            throw TestError.failure("HTTP \(status) should not yield a credential")
        } catch let error as ClaudeOAuthRefreshClient.RefreshError {
            try expect(error.isTerminal, "HTTP \(status) is a dead refresh token, not a retry")
        }
    }

    do {
        _ = try ClaudeOAuthRefreshClient.credentials(
            fromRefreshResponse: Data(), status: 503, base: base
        )
        throw TestError.failure("HTTP 503 should not yield a credential")
    } catch let error as ClaudeOAuthRefreshClient.RefreshError {
        try expect(!error.isTerminal, "a 503 is transient and must be retried")
    }

    // The token endpoint rate-limits without a Retry-After header, so a 429
    // must be both retryable and slower to retry than an ordinary blip.
    let rateLimited = ClaudeOAuthRefreshClient.RefreshError.rejected(status: 429)
    try expect(!rateLimited.isTerminal, "a 429 never means the refresh token is dead")
    try expect(rateLimited.retryDelay > ClaudeOAuthRefreshClient.RefreshError.malformedResponse.retryDelay,
               "a 429 backs off for longer than a transient parse failure")

    do {
        _ = try ClaudeOAuthRefreshClient.credentials(
            fromRefreshResponse: Data("not json".utf8), status: 200, base: base
        )
        throw TestError.failure("garbage body should not yield a credential")
    } catch let error as ClaudeOAuthRefreshClient.RefreshError {
        try expect(!error.isTerminal, "an unparseable body is transient")
    }
}

private func testClaudeRefreshRequestRequiresARefreshToken() throws {
    let withoutToken = makeClaudeCredential(refreshToken: nil)
    do {
        _ = try ClaudeOAuthRefreshClient.refreshRequest(for: withoutToken)
        throw TestError.failure("a credential with no refresh token cannot be renewed")
    } catch let error as ClaudeOAuthRefreshClient.RefreshError {
        try expect(error.isTerminal, "a missing refresh token is terminal")
    }

    let request = try ClaudeOAuthRefreshClient.refreshRequest(for: makeClaudeCredential())
    try expectEqual(request.httpMethod, "POST", "refresh is a POST")
    try expectEqual(request.url, ClaudeOAuthRefreshClient.tokenEndpoint, "targets the CLI's token endpoint")
    let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    try expectEqual(body?["grant_type"] as? String, "refresh_token", "uses the refresh grant")
    try expectEqual(body?["refresh_token"] as? String, "refresh-1", "sends the stored refresh token")
    try expectEqual(
        body?["client_id"] as? String,
        "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
        "reuses Claude Code's client id so the credential stays interchangeable"
    )
    try expect(
        (body?["scope"] as? String)?.contains("user:profile") == true,
        "requests the scope /api/oauth/usage needs"
    )
}

private func testClaudeCredentialExpiryDrivesCacheRefresh() throws {
    // Our copy of Claude Code's token is a cache, not a credential we can
    // renew: the only move once it ages is to read the CLI's item again.
    let fresh = makeClaudeCredential(expiresInHours: 8)
    try expect(!fresh.needsRefresh(buffer: 10 * 60), "a token with 8h left needs no re-read")

    let due = makeClaudeCredential(expiresInHours: 0.1)
    try expect(due.needsRefresh(buffer: 10 * 60), "inside the last ten minutes we look at the CLI's item again")
    try expect(!due.needsRefresh(buffer: 60), "but the cached token is still usable meanwhile")
}

private func testClaudeMirrorNeverStoresTheRefreshToken() throws {
    // Limit Counter does not renew the credential — Claude Code does. Keeping
    // a copy of the refresh token would buy nothing and would hand a future
    // code path the means to renew the CLI's lineage behind its back, which is
    // what led to writing the CLI's keychain item and to macOS asking for the
    // login password on every `security find-generic-password` the CLI runs.
    let adopted = makeClaudeCredential(refreshToken: "refresh-1", expiresInHours: 8)
    try expect(adopted.refreshToken != nil, "Claude Code's own item carries a refresh token")

    let mirrored = adopted.mirrorPayload
    try expect(mirrored["refreshToken"] == nil, "the mirror drops the refresh token")
    try expectEqual(mirrored["accessToken"] as? String, "access-1", "the mirror keeps the access token")
    try expectEqual(mirrored["subscriptionType"] as? String, "max", "plan metadata survives mirroring")
    try expectEqual(mirrored["rateLimitTier"] as? String, "default_claude_max_20x", "tier metadata survives mirroring")
    try expect(mirrored["expiresAt"] is NSNumber, "expiry is stored in Claude Code's integer-millisecond format")
}

private func testClaudeCreditsUseMinorCurrencyUnits() throws {
    for (currency, raw, expected) in [("USD", 1250.0, 12.5), ("JPY", 1250.0, 1250.0), ("BHD", 1250.0, 1.25)] {
        let balance = ClaudeUsageCreditMapper.prepaidBalance(from: ClaudePrepaidCreditsResponse(amount: raw, currency: currency))
        try expectEqual(balance?.amount, expected, "prepaid currency minor units")
        try expectEqual(balance?.unit, currency, "prepaid currency")
        try expectEqual(balance?.label, "Usage Credits", "purchased credit label")
    }
    try expectEqual(ClaudeUsageCreditMapper.prepaidBalance(from: ClaudePrepaidCreditsResponse(amount: 0, currency: "USD"))?.amount,
                    0, "known zero balance is retained")
    for amount in [-1.0, Double.infinity, Double.nan] {
        try expect(ClaudeUsageCreditMapper.prepaidBalance(from: ClaudePrepaidCreditsResponse(amount: amount, currency: "USD")) == nil,
                   "invalid prepaid values stay unavailable")
    }
    try expect(ClaudeUsageCreditMapper.prepaidBalance(from: ClaudePrepaidCreditsResponse(amount: 100, currency: "unknown")) == nil,
               "unknown currency is not guessed")
    let response = try claudeOAuthDecoder().decode(ClaudeOAuthUsageResponse.self, from: Data(#"{"extra_usage":{"is_enabled":true,"monthly_limit":5000,"used_credits":1250,"utilization":25,"currency":"USD"}}"#.utf8))
    let cap = ClaudeUsageCreditMapper.extraUsageBalances(from: response.extraUsage).first
    try expectEqual(cap?.amount, 37.5, "spending limit remaining converts cents")
    try expectEqual(cap?.label, "Extra usage limit remaining", "cap is identified separately from purchased credits")
    let usedOnly = ClaudeOAuthExtraUsage(isEnabled: true, monthlyLimit: nil, usedCredits: 1250, utilization: nil, currency: "USD")
    try expectEqual(ClaudeUsageCreditMapper.extraUsageBalances(from: usedOnly).first?.label, "Extra usage used", "spend is not called remaining")
    let disabled = ClaudeOAuthExtraUsage(isEnabled: false, monthlyLimit: 5000, usedCredits: 1250, utilization: 25, currency: "USD")
    try expect(ClaudeUsageCreditMapper.extraUsageBalances(from: disabled).isEmpty, "disabled usage does not invent spend availability")
}

private func testClaudeCreditOrganizationCacheIsTokenScoped() throws {
    let (defaults, suite) = isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let cache = ClaudeOAuthResponseCache(defaults: defaults, persistenceKey: "credit-test", legacySnapshotLoader: { nil })
    let org = "11111111-1111-4111-8111-111111111111"
    cache.storeOrganizationID(org, forToken: "first-token")
    try expectEqual(cache.cachedOrganizationID(forToken: "first-token"), org, "same token reuses its org")
    try expect(cache.cachedOrganizationID(forToken: "other-token") == nil, "rotated or different token cannot inherit old org")
    let relaunched = ClaudeOAuthResponseCache(defaults: defaults, persistenceKey: "credit-test", legacySnapshotLoader: { nil })
    try expect(relaunched.cachedOrganizationID(forToken: "first-token") == nil, "raw organization stays in process memory")
}

private final class ClaudeCreditURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func testClaudePrepaidCreditFetchIsOptionalAndReadOnly() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ClaudeCreditURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = ClaudePrepaidCreditsClient(session: session)
    let org = "11111111-1111-4111-8111-111111111111"
    ClaudeCreditURLProtocol.body = Data(#"{"amount":1250,"currency":"USD"}"#.utf8)
    let balance = await client.fetchBalance(token: "fixture-token", organizationID: org)
    try expectEqual(balance?.amount, 12.5, "prepaid fetched dollars")
    let request = ClaudeCreditURLProtocol.requests.last!
    try expectEqual(request.url?.absoluteString, "https://api.anthropic.com/api/oauth/organizations/\(org)/prepaid/credits", "known official endpoint")
    try expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token", "same OAuth account")
    try expectEqual(request.value(forHTTPHeaderField: "x-organization-uuid"), org, "organization routing header")
    try expect(request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies, "read-only credit request")
    for status in [401, 403, 404, 429, 503] {
        ClaudeCreditURLProtocol.status = status
        let failed = await client.fetchBalance(token: "fixture-token", organizationID: org)
        try expect(failed == nil, "supplemental failure remains unavailable")
    }
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"amount":true,"currency":"USD"}"#.utf8)
    let invalid = await client.fetchBalance(token: "fixture-token", organizationID: org)
    try expect(invalid == nil, "malformed credit response stays unavailable")
    let before = ClaudeCreditURLProtocol.requests.count
    let missing = await client.fetchBalance(token: "fixture-token", organizationID: nil)
    try expect(missing == nil && ClaudeCreditURLProtocol.requests.count == before, "no request without verified organization")
    try expect(ClaudePrepaidCreditsClient.request(token: "fixture", organizationID: "../another") == nil, "invalid organization rejected")
}

private func testAnthropicCostReportParsesCentsAndFailsClosed() throws {
    let page = Data(#"{"data":[{"starting_at":"2026-10-01T00:00:00Z","ending_at":"2026-10-02T00:00:00Z","results":[{"currency":"USD","amount":"1234.5","workspace_id":null,"description":"Claude Opus 5.5 Usage - Input Tokens","cost_type":"tokens"},{"currency":"USD","amount":"65.5"}]},{"starting_at":"2026-10-02T00:00:00Z","ending_at":"2026-10-03T00:00:00Z","results":[]}],"has_more":true,"next_page":"page_abc"}"#.utf8)
    let parsed = APIUsageCostReportParser.anthropicPage(page)
    try expect(parsed != nil, "documented page shape parses")
    try expectEqual(parsed!.cents, 1300, "decimal-string cents are summed")
    try expectEqual(parsed!.bucketCount, 2, "every daily bucket counts, even an empty one")
    try expectEqual(parsed!.lineItemCount, 2, "line items counted")
    try expectEqual(parsed!.nextPage, "page_abc", "pagination cursor read from has_more + next_page")

    let last = Data(#"{"data":[{"results":[{"amount":"5"}]}],"has_more":false,"next_page":null}"#.utf8)
    try expect(APIUsageCostReportParser.anthropicPage(last)?.nextPage == nil, "no cursor once has_more is false")
    try expectEqual(APIUsageCostReportParser.anthropicPage(Data(#"{"data":[]}"#.utf8))?.cents, 0, "an empty month is a real zero")

    for body in [
        #"{"data":[{"results":[{"amount":"abc"}]}]}"#,
        #"{"data":[{"results":[{"amount":true}]}]}"#,
        #"{"data":[{"results":[{"amount":"100","currency":"EUR"}]}]}"#,
        #"{"data":[{"results":[{"amount":"100"},"oops"]}]}"#,
        #"{"data":"nope"}"#,
        "not json"
    ] {
        try expect(APIUsageCostReportParser.anthropicPage(Data(body.utf8)) == nil,
                   "an unreadable amount withholds the whole page instead of reporting zero: \(body)")
    }
}

private func testAPIUsagePeriodAndAnthropicRequestShape() throws {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime]
    let now = iso.date(from: "2026-10-08T01:48:41Z")!
    let period = APIUsagePeriod.utcMonthToDate(now: now)
    try expectEqual(iso.string(from: period.start), "2026-10-01T00:00:00Z", "period starts at the UTC month")
    try expectEqual(iso.string(from: period.end), "2026-10-08T01:48:00Z", "period end is truncated to the minute")
    try expectEqual(iso.string(from: period.nextReset), "2026-11-01T00:00:00Z", "the figure resets at the next UTC month")

    let request = APIUsageReportClient.anthropicRequest(adminKey: "sk-ant-admin01-test", period: period)
    let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
    try expectEqual(components.scheme, "https", "TLS only")
    try expectEqual(components.host, "api.anthropic.com", "documented host")
    try expectEqual(components.path, "/v1/organizations/cost_report", "documented cost report endpoint")
    let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    try expectEqual(query["starting_at"], "2026-10-01T00:00:00Z", "RFC 3339 range start")
    try expectEqual(query["ending_at"], "2026-10-08T01:48:00Z", "RFC 3339 range end")
    try expectEqual(request.value(forHTTPHeaderField: "x-api-key"), "sk-ant-admin01-test", "admin key goes in x-api-key")
    try expectEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01", "versioned request")
    try expect(request.value(forHTTPHeaderField: "Authorization") == nil, "no bearer header for an admin key")
    try expect(request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies, "read-only, cookie-free request")
    let paged = APIUsageReportClient.anthropicRequest(adminKey: "k", period: period, page: "page_abc")
    try expect(paged.url!.query!.contains("page=page_abc"), "pagination cursor forwarded")

    let credentials = ProviderCredential(extraFields: [
        APIUsageCredentialField.anthropicAdminKey: "  sk-ant-admin01-test \n",
        APIUsageCredentialField.openAIProjectID: "proj_ok-1"
    ])
    try expectEqual(APIUsageCredentialField.adminKey(for: .anthropic, in: credentials), "sk-ant-admin01-test", "stored key is trimmed")
    try expect(APIUsageCredentialField.adminKey(for: .openai, in: credentials) == nil, "the other provider's slot is separate")
    try expectEqual(APIUsageCredentialField.openAIProjectID(in: credentials), "proj_ok-1", "documented id alphabet accepted")
    try expect(APIUsageCredentialField.openAIProjectID(in: ProviderCredential(extraFields: [APIUsageCredentialField.openAIProjectID: "proj_x&y=1"])) == nil,
               "query metacharacters never reach the URL")
}

private func testAPIUsageLaneServesFreshThenBacksOffAndFilesUnderUsageCredits() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ClaudeCreditURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer {
        session.invalidateAndCancel()
        ClaudeCreditURLProtocol.status = 200
        ClaudeCreditURLProtocol.body = Data()
    }
    nonisolated(unsafe) var clock = Date(timeIntervalSince1970: 1_791_000_000)
    let lane = APIUsageReportLane(client: APIUsageReportClient(session: session), freshTTL: 900, failureBackoff: 300, now: { clock })
    let credentials = ProviderCredential(extraFields: [APIUsageCredentialField.anthropicAdminKey: "sk-ant-admin01-test"])
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"1234","currency":"USD"}]}],"has_more":false}"#.utf8)
    let before = ClaudeCreditURLProtocol.requests.count

    let first = await lane.report(for: .anthropic, credentials: credentials)
    try expectEqual(first?.amount, 12.34, "cents become dollars")
    try expectEqual(first?.label, "Console API", "Anthropic lane label")
    try expectEqual(first?.currency, "USD", "cost report is USD only")
    try expectEqual(first?.detail, "Month to date (UTC) · Anthropic Console cost report", "subtitle names the source")
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 1, "one request for a cold read")
    try expectEqual(ClaudeCreditURLProtocol.requests.last?.url?.host, "api.anthropic.com", "key sent only to its own host")

    clock = clock.addingTimeInterval(60)
    let second = await lane.report(for: .anthropic, credentials: credentials)
    try expectEqual(second, first, "a fresh report is served as-is")
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 1, "no request inside the fresh window")

    clock = clock.addingTimeInterval(900)
    ClaudeCreditURLProtocol.status = 401
    let stale = await lane.report(for: .anthropic, credentials: credentials)
    try expect(stale?.isStale == true && stale?.amount == 12.34 && stale?.id == first?.id,
               "a failure after a successful read serves the last figure flagged stale")
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 2, "the stale read did try the network once")

    clock = clock.addingTimeInterval(60)
    _ = await lane.report(for: .anthropic, credentials: credentials)
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 2, "failures back off instead of hammering the endpoint")

    let none = await lane.report(for: .anthropic, credentials: ProviderCredential(accessToken: "oauth-only"))
    try expect(none == nil && ClaudeCreditURLProtocol.requests.count == before + 2, "no admin key means no lane and no request")

    let cold = APIUsageReportLane(client: APIUsageReportClient(session: session), now: { clock })
    ClaudeCreditURLProtocol.status = 403
    let failed = await cold.report(for: .anthropic, credentials: credentials)
    try expect(failed?.amount == nil, "a failed cold read never reports a number")
    try expect(failed?.failureMessage?.contains("organisation admin key") == true, "the row explains that a workspace or seat key cannot read the report")
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"oops"}]}]}"#.utf8)
    let unreadable = APIUsageReportLane(client: APIUsageReportClient(session: session), now: { clock })
    let withheld = await unreadable.report(for: .anthropic, credentials: credentials)
    try expect(withheld?.amount == nil && withheld?.failureMessage?.contains("withheld") == true, "unreadable amounts are withheld, not zeroed")

    let snapshot = QuotaSnapshot(providerID: .claude, displayName: "Claude Code").withAPIUsage(first)
    let row = snapshot.apiUsageCredits
    try expectEqual(row?.label, "Claude · Console API", "row is named for the API organisation, not the seat")
    try expectEqual(row?.id, "usage-credits|claude|api-usage", "its own meter identity")
    try expect(row?.id != snapshot.usageCredits?.id, "distinct from the account's own credit row")
    try expectEqual(row?.balance?.label, "API usage", "balance label")
    try expectEqual(row?.valueText, QuotaBalance(label: "x", amount: 12.34, unit: "USD").valueText, "formatted like every other USD balance")
    try expectEqual(snapshot.usageCreditRows.count, 2, "the account row and the API row both file under Usage Credits")
    let labelled = snapshot.withAccount(slot: "k7f2q1", label: "Work", fingerprint: nil)
    try expectEqual(labelled.apiUsageCredits?.label, "Claude · Console API · Work", "account badge carries over")
    try expectEqual(labelled.apiUsage, first, "stamping the account keeps the report")
    let failedRow = snapshot.withAPIUsage(failed).apiUsageCredits
    try expect(failedRow?.balance == nil && failedRow?.unavailableReason == failed?.failureMessage, "a failed report shows its reason in the row")
    try expect(snapshot.withAPIUsage(nil).apiUsageCredits == nil, "clearing the key clears the row")

    let decoded = try JSONDecoder().decode(QuotaSnapshot.self, from: JSONEncoder().encode(snapshot))
    try expectEqual(decoded.apiUsage, first, "the report persists with the snapshot")
    let legacy = Data(#"{"providerID":"claude","displayName":"Claude Code","fetchState":"success"}"#.utf8)
    try expect(try JSONDecoder().decode(QuotaSnapshot.self, from: legacy).apiUsage == nil, "snapshots written before the field decode unchanged")
}

private func testClaudeConsoleReportingWorksWithoutSubscription() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ClaudeCreditURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"250","currency":"USD"}]}],"has_more":false}"#.utf8)
    let account = ProviderAccountKey(providerID: .claude, slot: "apitest")
    let lane = APIUsageReportLane(client: APIUsageReportClient(session: session))
    let client = ClaudeProviderClient(apiUsageLane: lane)
    let credentials = ProviderCredential(
        accessToken: "sk-ant-admin01-fixture",
        customEndpoint: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    )
    let before = ClaudeCreditURLProtocol.requests.count
    let result = try await client.fetchSnapshot(credentials: credentials, account: account, userInitiated: false)
    try expectEqual(result.apiUsage?.amount, 2.5, "an admin-only account reads Console spend")
    try expectEqual(result.accountKey, account, "the report belongs to the requested account")
    try expect(result.windows.isEmpty && result.fetchState.isHealthy, "a Console-only account has no fabricated subscription usage")
    try expect(result.signals.contains { $0.title == "Claude Code usage unavailable" }, "the missing subscription is explained")
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 1, "the legacy Admin key reaches only the cost endpoint")
    try expectEqual(ClaudeCreditURLProtocol.requests.last?.url?.path, "/v1/organizations/cost_report", "only billing is requested")
    ClaudeCreditURLProtocol.status = 403
    let rejected = ClaudeProviderClient(apiUsageLane: APIUsageReportLane(client: APIUsageReportClient(session: session)))
    let failed = try await rejected.fetchSnapshot(credentials: credentials, account: account, userInitiated: false)
    try expect(failed.apiUsageCredits?.balance == nil && failed.apiUsageCredits?.unavailableReason?.contains("Admin API") == true,
               "an invalid API key is explained even without a subscription")
    ClaudeCreditURLProtocol.status = 200
}

private func testPrepaidTrackingPeriodAndManualRefresh() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ClaudeCreditURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    nonisolated(unsafe) var clock = makeDate("2026-10-12T12:00:00Z")
    let lane = APIUsageReportLane(client: APIUsageReportClient(session: session), now: { clock })
    var fields = [APIUsageCredentialField.anthropicAdminKey: "sk-ant-admin01-fixture",
                  APIUsageCredentialField.anthropicPrepaidAmountUSD: "25.00",
                  APIUsageCredentialField.anthropicPrepaidStartDate: "2026-09-20"]
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"1234","currency":"USD"}]}],"has_more":false}"#.utf8)
    let first = await lane.report(for: .anthropic, credentials: ProviderCredential(extraFields: fields))
    try expectEqual(first?.amount, 12.34, "spend stays available alongside the prepaid estimate")
    try expectEqual(first?.balance?.amount, 12.66, "remaining funds subtract spend since the chosen date")
    try expect(first?.balance?.resetDate == nil, "prepaid funds do not reset every month")
    try expect(first?.balance?.subtitle?.contains("spent of") == true, "the credit row includes spend and allocation")
    let query = URLComponents(url: ClaudeCreditURLProtocol.requests.last!.url!, resolvingAgainstBaseURL: false)!.queryItems!
    try expectEqual(query.first { $0.name == "starting_at" }?.value, "2026-09-20T00:00:00Z", "prepaid start date controls billing scope")
    let before = ClaudeCreditURLProtocol.requests.count
    clock = clock.addingTimeInterval(61)
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"1300","currency":"USD"}]}],"has_more":false}"#.utf8)
    let manual = await lane.report(for: .anthropic, credentials: ProviderCredential(extraFields: fields), userInitiated: true)
    try expectEqual(manual?.amount, 13, "manual refresh updates spend after the one-minute polling allowance")
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 1, "manual refresh bypasses the long fresh window")
    _ = await lane.report(for: .anthropic, credentials: ProviderCredential(extraFields: fields), userInitiated: true)
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 1, "refresh bursts remain throttled")
    fields[APIUsageCredentialField.anthropicPrepaidAmountUSD] = "10"
    let exhausted = await lane.report(for: .anthropic, credentials: ProviderCredential(extraFields: fields))
    try expectEqual(exhausted?.balance?.amount, 0, "exhausted prepaid allocation is clamped at zero")
    try expectEqual(exhausted?.amount, 13, "overspend remains visible")
    try expectEqual(ClaudeCreditURLProtocol.requests.count, before + 1, "editing the allocation reuses the same spend reading")
    fields[APIUsageCredentialField.anthropicPrepaidAmountUSD] = "invalid"
    let invalidAmount = await lane.report(for: .anthropic, credentials: ProviderCredential(extraFields: fields))
    try expect(invalidAmount?.amount == nil, "an invalid prepaid amount does not silently switch to monthly spend")
    fields[APIUsageCredentialField.anthropicPrepaidAmountUSD] = "10"
    fields[APIUsageCredentialField.anthropicPrepaidStartDate] = "2026-11-01"
    let invalid = await lane.report(for: .anthropic, credentials: ProviderCredential(extraFields: fields))
    try expect(invalid?.amount == nil && invalid?.failureMessage?.contains("start date") == true, "future tracking dates withhold the estimate")
    try expect(ClaudePrepaidTracking.startDate("2026-02-30") == nil, "invalid calendar dates are rejected")
    let decoded = try JSONDecoder().decode(QuotaAPIUsageReport.self, from: JSONEncoder().encode(first!))
    try expectEqual(decoded.prepaidAmountUSD, 25, "prepaid configuration follows snapshots to iOS")
}

private func testSlowSubscriptionDoesNotBlockConsoleSpend() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ClaudeCreditURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"100","currency":"USD"}]}],"has_more":false}"#.utf8)
    let client = ClaudeProviderClient(
        apiUsageLane: APIUsageReportLane(client: APIUsageReportClient(session: session)),
        subscriptionWaitSeconds: 0.01,
        subscriptionFetcher: { _, _, _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return QuotaSnapshot(providerID: .claude, displayName: "Claude Code")
        }
    )
    let start = Date()
    let reading = try await client.fetchSnapshot(
        credentials: ProviderCredential(extraFields: [APIUsageCredentialField.anthropicAdminKey: "sk-ant-admin01-fixture"]),
        account: ProviderAccountKey(providerID: .claude, slot: "slowapi"), userInitiated: false
    )
    try expectEqual(reading.apiUsage?.amount, 1, "the completed cost report survives a stalled subscription fetch")
    try expect(Date().timeIntervalSince(start) < 2, "the provider returns within its subscription wait budget")
}

private func testAPIReportingCacheChangesMonth() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ClaudeCreditURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    nonisolated(unsafe) var clock = makeDate("2026-10-31T23:59:00Z")
    let lane = APIUsageReportLane(client: APIUsageReportClient(session: session), now: { clock })
    let credentials = ProviderCredential(extraFields: [APIUsageCredentialField.anthropicAdminKey: "sk-ant-admin01-fixture"])
    ClaudeCreditURLProtocol.status = 200
    ClaudeCreditURLProtocol.body = Data(#"{"data":[{"results":[{"amount":"1000","currency":"USD"}]}]}"#.utf8)
    _ = await lane.report(for: .anthropic, credentials: credentials)
    clock = makeDate("2026-11-01T00:01:00Z")
    ClaudeCreditURLProtocol.body = Data(#"{"data":[],"has_more":false}"#.utf8)
    let next = await lane.report(for: .anthropic, credentials: credentials)
    try expectEqual(next?.amount, 0, "a new month cannot reuse last month's bill inside the cache TTL")
    try expectEqual(next?.periodStart, makeDate("2026-11-01T00:00:00Z"), "billing period advances")
}

private func testClaudeSecurityToolReadMirrorsClaudeCode() throws {
    // Verified against Claude Code 2.1.295: it reads its own item with
    // `security find-generic-password -a <user> -w -s <service>`. Sending the
    // same request from the same tool is what makes the read prompt-free.
    try expectEqual(
        ClaudeCodeSecurityToolReader.arguments(service: "Claude Code-credentials-ba2961b5", account: "chris"),
        ["find-generic-password", "-a", "chris", "-w", "-s", "Claude Code-credentials-ba2961b5"],
        "the request is the one Claude Code itself makes"
    )
    try expectEqual(ClaudeCodeSecurityToolReader.executablePath, "/usr/bin/security", "only Apple's tool, by absolute path")

    let environment = ClaudeCodeSecurityToolReader.environment(
        inheriting: ["HOME": "/Users/chris/Library/Containers/com.chrisizatt.LLMUsageCounter/Data", "PATH": "/usr/bin"],
        homeDirectory: "/Users/chris"
    )
    try expectEqual(environment["HOME"], "/Users/chris", "the tool looks for the login keychain under the real home, not the sandbox container")
    try expectEqual(environment["PATH"], "/usr/bin", "everything else is inherited")

    let json = Data(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x"}}"#.utf8)
    try expectEqual(ClaudeCodeSecurityToolReader.payload(fromOutput: json + Data("\n".utf8)), json, "the trailing newline -w prints is dropped")
    try expectEqual(ClaudeCodeSecurityToolReader.payload(fromOutput: json), json, "no newline is fine too")
    try expect(ClaudeCodeSecurityToolReader.payload(fromOutput: Data("\n".utf8)) == nil, "an empty answer is no payload")
    let hex = json.map { String(format: "%02x", $0) }.joined()
    try expectEqual(
        ClaudeCodeSecurityToolReader.payload(fromOutput: Data("0x\(hex)  \"{...}\"\n".utf8)),
        json,
        "the hex rendering the tool uses for non-printable secrets is decoded"
    )
    try expectEqual(
        ClaudeCodeSecurityToolReader.payload(fromOutput: Data("0xZZ".utf8)),
        Data("0xZZ".utf8),
        "text that merely starts with 0x is kept verbatim"
    )
}

private func testClaudeSecurityToolExitStatusesAreClassified() throws {
    func result(
        status: Int32,
        stdout: String = "",
        stderr: String = "",
        timedOut: Bool = false,
        launchError: String? = nil
    ) -> ClaudeCodeSecurityToolReader.CommandResult {
        ClaudeCodeSecurityToolReader.CommandResult(
            launchError: launchError,
            timedOut: timedOut,
            status: status,
            stdout: Data(stdout.utf8),
            stderr: Data(stderr.utf8),
            durationMilliseconds: 1
        )
    }
    try expectEqual(
        ClaudeCodeSecurityToolReader.outcome(from: result(status: 0, stdout: "{\"a\":1}\n")),
        .payload(Data("{\"a\":1}".utf8)),
        "exit 0 carries the secret"
    )
    try expectEqual(
        ClaudeCodeSecurityToolReader.outcome(from: result(
            status: 44,
            stderr: "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain."
        )),
        .itemNotFound,
        "errSecItemNotFound's low byte is 44, the exit status Claude Code itself keys on"
    )
    guard case .failed(let interaction) = ClaudeCodeSecurityToolReader.outcome(from: result(status: 36)) else {
        throw TestError.failure("exit 36 is a failure")
    }
    try expect(interaction.contains("user interaction is not allowed"), "errSecInteractionNotAllowed is named: \(interaction)")
    guard case .failed(let stopped) = ClaudeCodeSecurityToolReader.outcome(from: result(status: -1, timedOut: true)) else {
        throw TestError.failure("a timeout is a failure")
    }
    try expect(stopped.contains("stopped"), "a stopped tool says so: \(stopped)")
    guard case .failed(let empty) = ClaudeCodeSecurityToolReader.outcome(from: result(status: 0)) else {
        throw TestError.failure("exit 0 without output is a failure")
    }
    try expect(empty.contains("empty"), "an empty answer is reported: \(empty)")
    guard case .failed(let launch) = ClaudeCodeSecurityToolReader.outcome(from: result(status: -1, launchError: "sandbox")) else {
        throw TestError.failure("a launch failure is a failure")
    }
    try expect(launch.contains("sandbox"), "the launch error is carried: \(launch)")
}

private func testClaudeKeychainAccessListDecidesWhoReadsSilently() throws {
    typealias Entry = ClaudeCodeKeychainAccessInspector.DecryptEntry
    typealias Access = ClaudeCodeKeychainItemAccess
    let app = ["/Applications/Limit Counter.app"]
    let team = "8CZML8FK2D"
    func access(
        _ entries: [Entry],
        partitions: String?,
        incomplete: Bool = false
    ) -> Access {
        ClaudeCodeKeychainAccessInspector.access(
            decryptEntries: entries,
            partitionList: partitions,
            inspectionIncomplete: incomplete,
            thisAppPaths: app,
            thisAppTeamIdentifier: team
        )
    }

    // What Claude Code writes: `security add-generic-password -U`, no -T.
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security"])], partitions: "apple-tool:"),
        Access(securityTool: .trusted, thisApp: .untrusted),
        "a fresh Claude Code item trusts the security tool and nobody else"
    )
    // After the user clicked Always Allow for Limit Counter.
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", "/Applications/Limit Counter.app"])], partitions: "apple-tool:,teamid:8CZML8FK2D"),
        Access(securityTool: .trusted, thisApp: .trusted),
        "Always Allow adds the app to the ACL and its Team ID to the partition list"
    )
    // After Claude Code's next renewal: the ACL entry survives, the partition
    // grant does not (CodexBar #3798 traced exactly this).
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", "/Applications/Limit Counter.app"])], partitions: "apple-tool:"),
        Access(securityTool: .trusted, thisApp: .untrusted),
        "the renewal drops the app's partition grant, so an in-process read would prompt again — the tool still reads"
    )
    let plist = "<?xml version=\"1.0\"?><plist><dict><key>Partitions</key><array><string>apple-tool:</string><string>teamid:8CZML8FK2D</string></array></dict></plist>"
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", "/Applications/Limit Counter.app"])], partitions: plist),
        Access(securityTool: .trusted, thisApp: .trusted),
        "the plist spelling of the partition list reads the same"
    )
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", "/Applications/Limit Counter.app"])], partitions: nil),
        Access(securityTool: .trusted, thisApp: .trusted),
        "an item without a partition list (pre-Sierra) has nothing to veto with"
    )
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", "/Applications/Limit Counter.app"])], partitions: "Claude Code-credentials"),
        Access(securityTool: .trusted, thisApp: .trusted),
        "a description that is not a partition list vetoes nothing"
    )
    try expectEqual(
        access([Entry(applicationPaths: nil)], partitions: "apple-tool:"),
        Access(securityTool: .trusted, thisApp: .untrusted),
        "an ACL open to every application still answers to the partition list"
    )
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security"], promptSelector: 1)], partitions: "apple-tool:"),
        Access(securityTool: .untrusted, thisApp: .untrusted),
        "an entry that always wants the password counts for nobody"
    )
    try expectEqual(
        access([Entry(applicationPaths: ["/Applications/Other.app"])], partitions: nil, incomplete: true),
        Access(securityTool: .unknown, thisApp: .unknown),
        "a rejection drawn from an incomplete reading is not a rejection"
    )
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security"])], partitions: "apple-tool:", incomplete: true),
        Access(securityTool: .trusted, thisApp: .unknown),
        "but a trust that was read stands"
    )
    try expectEqual(access([], partitions: "apple-tool:"), .unknown, "no readable entries means no verdict")
    try expectEqual(ClaudeCodeKeychainAccessInspector.partitionListAllows(nil, "apple-tool:"), nil, "no list, no answer")
    try expectEqual(ClaudeCodeKeychainAccessInspector.partitionListAllows("teamid:ABC", "apple-tool:"), false, "a list without the partition says no")

    // macOS hands the partition list over hex-encoded, as the plist
    // `security dump-keychain -a` prints. This is a Claude Code item after
    // "Always Allow" for Limit Counter, read on macOS 26.
    func hexPlist(_ partitions: [String]) -> String {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>\n\t<key>Partitions</key>\n\t<array>\n"
            + partitions.map { "\t\t<string>\($0)</string>\n" }.joined()
            + "\t</array>\n</dict>\n</plist>\n"
        return xml.utf8.map { String(format: "%02x", $0) }.joined()
    }
    let granted = hexPlist(["apple-tool:", "teamid:\(team)"])
    try expect(
        ClaudeCodeKeychainAccessInspector.decodedPartitionList(granted).contains("<key>Partitions</key>"),
        "a hex-encoded partition plist is decoded before it is read"
    )
    try expectEqual(ClaudeCodeKeychainAccessInspector.decodedPartitionList("apple-tool:"), "apple-tool:", "plain text passes through")
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", app[0]])], partitions: granted),
        Access(securityTool: .trusted, thisApp: .trusted),
        "a hex-encoded list that names both partitions lets both read"
    )
    try expectEqual(
        access([Entry(applicationPaths: ["/usr/bin/security", app[0]])], partitions: hexPlist(["apple-tool:"])),
        Access(securityTool: .trusted, thisApp: .untrusted),
        "a hex-encoded list without this app's team vetoes the in-process read"
    )
}

private func testClaudeKeychainReadRoutesNeverPromptInTheBackground() throws {
    typealias Access = ClaudeCodeKeychainItemAccess
    func routes(_ access: Access, interactive: Bool) -> [ClaudeCodeKeychainReadRoute] {
        ClaudeCodeKeychainReadPlanner.routes(for: access, allowsInteraction: interactive)
    }
    let fresh = Access(securityTool: .trusted, thisApp: .untrusted)
    try expectEqual(routes(fresh, interactive: false), [.securityTool], "a background cycle reads a Claude Code item through the security tool and nothing else")
    try expectEqual(routes(fresh, interactive: true), [.securityTool, .inProcessInteractive], "an explicit refresh keeps the prompting read as its last resort")
    let granted = Access(securityTool: .trusted, thisApp: .trusted)
    try expectEqual(routes(granted, interactive: false), [.securityTool, .inProcessSilent], "a silent in-process read backs the tool up while the grant lasts")
    let foreign = Access(securityTool: .untrusted, thisApp: .untrusted)
    try expectEqual(routes(foreign, interactive: false), [], "nothing silent works: the background leaves the item alone and says so")
    try expectEqual(routes(foreign, interactive: true), [.inProcessInteractive], "only an explicit refresh may ask")
    try expectEqual(routes(.unknown, interactive: false), [], "an unreadable access list is never a licence to risk a prompt")
    try expectEqual(routes(.unknown, interactive: true), [.inProcessInteractive], "but the user may still be asked when they refresh")
}

private func testClaudeNoUIQueryMarksLegacyKeychainReadsNonInteractive() throws {
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
    ClaudeCodeKeychainNoUIQuery.apply(to: &query)
    try expectEqual(
        ClaudeCodeKeychainNoUIQuery.authenticationUIFailPolicy,
        "u_AuthUIF",
        "kSecUseAuthenticationUIFail resolves to the value it has always had"
    )
    try expectEqual(
        query[kSecUseAuthenticationUI as String] as? String,
        "u_AuthUIF",
        "the UI-fail policy is what makes a login-keychain read fail instead of prompting"
    )
    let context = query[kSecUseAuthenticationContext as String] as? LAContext
    try expect(context?.interactionNotAllowed == true, "the LocalAuthentication switch is set as well")
}

@main
private enum ClaudeUsageTestRunner {
    static func main() async throws {
        try testClaudeCreditsUseMinorCurrencyUnits()
        try testClaudeCreditOrganizationCacheIsTokenScoped()
        try await testClaudePrepaidCreditFetchIsOptionalAndReadOnly()
        try testAnthropicCostReportParsesCentsAndFailsClosed()
        try testAPIUsagePeriodAndAnthropicRequestShape()
        try await testAPIUsageLaneServesFreshThenBacksOffAndFilesUnderUsageCredits()
        try await testClaudeConsoleReportingWorksWithoutSubscription()
        try await testPrepaidTrackingPeriodAndManualRefresh()
        try await testSlowSubscriptionDoesNotBlockConsoleSpend()
        try await testAPIReportingCacheChangesMonth()
        try testClaudeHeatmapBucketingRetainsFullWindow()
        try testClaudeLocalSnapshotCountsForksOnceAcrossWindowsAndBuckets()
        try testClaudeScanLeavesOtherProfilesCachedWhenOffline()
        try testClaudeFableWindowWithoutResetStillDisplays()
        try testClaudeMissingFableWindowDoesNotDisplay()
        try testClaudeFableWindowFromWeeklyScopedLimit()
        try testClaudeUsageResponseBuildsFableFromLimits()
        try testClaudeOpusWindowUsesSameRule()
        try testClaudeProfileResolvesLiveMax20Plan()
        try testClaudePlanResolverRetainsCredentialFallback()
        try testClaudeQuotaPlanStaysWithTheSelectedCredential()
        try testClaudeOAuthCacheFreshReadsDoNotSlideTTL()
        try testClaudeOAuthCacheRejectsTranscriptSnapshots()
        try testClaudeOAuthCachePersistsQuotaOnlyAcrossInstances()
        try testClaudeCodeKeychainFallbackIsOptIn()
        try testClaudeRateLimitCooldownDoesNotRequestKeychain()
        try testClaudeJSONLReaderStreamsAcrossChunkBoundaries()
        try testClaudeJSONLReaderBoundsOversizedTranscriptsToTail()
        try testClaudeHeatmapHistoryPreservesUnscannedBuckets()
        try testClaudeAGBenchRunsDoNotDoubleCountTranscriptUsage()
        try testClaudeAGBenchRecoversRunsMissingFromTranscripts()
        try testClaudeAGBenchMergeIsIdempotentAcrossRefreshes()
        try testDeduplicatorCollapsesEventsSharedAcrossProviders()
        try testDeduplicatorCollapsesContentRepeatsWithinAProvider()
        try testDeduplicatorKeepsMatchingEventsFromDifferentProviders()
        try testDeduplicatorKeepsDistinctEventsInTheSameSecond()
        try testClaudeRefreshGrantAdoptsRotatedToken()
        try testClaudeRefreshGrantKeepsTokenWhenServerDoesNotRotate()
        try testClaudeRefreshFailuresAreClassified()
        try testClaudeRefreshRequestRequiresARefreshToken()
        try testClaudeCredentialExpiryDrivesCacheRefresh()
        try testClaudeMirrorNeverStoresTheRefreshToken()
        try testClaudeSecurityToolReadMirrorsClaudeCode()
        try testClaudeSecurityToolExitStatusesAreClassified()
        try testClaudeKeychainAccessListDecidesWhoReadsSilently()
        try testClaudeKeychainReadRoutesNeverPromptInTheBackground()
        try testClaudeNoUIQueryMarksLegacyKeychainReadsNonInteractive()
        print("Claude usage tests passed")
    }
}

private func testClaudeRateLimitCooldownDoesNotRequestKeychain() throws {
    let suiteName = "claude-retry-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let cache = ClaudeOAuthResponseCache(defaults: defaults, persistenceKey: "test", legacySnapshotLoader: { nil })
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    cache.deferRequests(retryAfter: "600", now: now)
    try expect(cache.isBackingOff(now: now.addingTimeInterval(599)), "honor vendor Retry-After")
    try expect(!cache.isBackingOff(now: now.addingTimeInterval(600)), "cooldown eventually expires")
    let restarted = ClaudeOAuthResponseCache(defaults: defaults, persistenceKey: "test", legacySnapshotLoader: { nil })
    try expect(restarted.isBackingOff(now: now), "restarting must not bypass cooldown")
    try expect(!ProviderFetchError.rateLimited.shouldRecoverClaudeOAuthFromKeychain, "429 never triggers reauthorization")
}
