import Foundation
import os

/// Builds daily token and cost estimates from Muse Code session journals under
/// `$XDG_DATA_HOME/muse/sessions/YYYY/MM/DD/<id>/session.jsonl` (default `~/.local/share/muse`),
/// including nested `subagent/*/session.jsonl` files. Parses `model_completed` envelopes
/// (`input_tokens` includes cache reads/writes; `output_tokens` includes reasoning) and ignores
/// duplicate `goal_usage_attribution` lines.
struct MuseLogUsageScanner: Sendable {
    var environment: EnvironmentReading
    var homeDirectory: @Sendable () -> URL
    private let sessionScanner: IncrementalJSONLScanner<Entry>

    private static let sharedSessionScanner = IncrementalJSONLScanner<Entry>(
        logTag: LogTag.plugin("muse"),
        persistence: JSONLScanCachePersistence(namespace: "muse", schemaVersion: 1)
    )

    /// Reuses the last dedup + aggregation when nothing changed: same scanner actor, directory
    /// identity, revision, discovered files digest, window start, calendar, and pricing snapshot.
    private struct ScanMemo {
        var scannerID: ObjectIdentifier
        var identity: String
        var revision: Int
        var filesDigest: Int64
        var since: Date
        var calendarKey: String
        var pricing: ModelPricing
        var scan: LogUsageScan
    }

    private static let scanMemo = OSAllocatedUnfairLock<ScanMemo?>(initialState: nil)

    init(
        environment: EnvironmentReading = ProcessEnvironmentReader(),
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        incrementalScanner: IncrementalJSONLScanner<Entry>? = nil
    ) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.sessionScanner = incrementalScanner ?? Self.sharedSessionScanner
    }

    static func flushPersistentCacheWrites() async {
        await sharedSessionScanner.flushPendingWrites()
    }

    /// Cheap local footprint probe used by provider auto-enablement. A sessions directory with no
    /// `session.jsonl` files is not a login — `scan()` would have nothing to read. Stops at the
    /// first journal so auto-enable does not walk a large session tree.
    func hasSessionFootprint() -> Bool {
        let directory = sessionsDirectory.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: []
        ) else { return false }
        for case let url as URL in enumerator {
            guard url.lastPathComponent == "session.jsonl",
                  (try? url.resourceValues(forKeys: Set(keys)))?.isRegularFile == true
            else { continue }
            return true
        }
        return false
    }

    func scan(daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing) async -> LogUsageScan? {
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let directory = sessionsDirectory
        let identity = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let discovered = Self.sessionFiles(under: directory, since: since)
        guard !discovered.isEmpty else {
            _ = await sessionScanner.items(
                from: [], since: since, cacheIdentity: identity, tailParser: Self.sessionTailParser
            )
            return nil
        }

        let filesDigest = JSONLScanning.digest(of: discovered)
        let calendarKey = DailyUsageAccumulator.calendarMemoKey
        let scannerID = ObjectIdentifier(sessionScanner)
        let matchedMemo: ScanMemo? = Self.scanMemo.withLock { cached in
            guard let cached,
                  cached.scannerID == scannerID,
                  cached.identity == identity,
                  cached.since == since,
                  cached.calendarKey == calendarKey,
                  cached.pricing === pricing
            else { return nil }
            return cached
        }
        guard let result = await sessionScanner.outputIfChanged(
            from: discovered,
            since: since,
            cacheIdentity: identity,
            filesDigest: filesDigest,
            matchingRevision: matchedMemo?.revision,
            matchingDigest: matchedMemo?.filesDigest,
            tailParser: Self.sessionTailParser
        ), !Task.isCancelled else { return nil }

        switch result {
        case .unchanged:
            return matchedMemo?.scan
        case .updated(let output):
            let scan = Self.aggregate(Self.dedup(output.items), since: since, pricing: pricing)
            Self.scanMemo.withLock {
                $0 = ScanMemo(
                    scannerID: scannerID,
                    identity: identity,
                    revision: output.revision,
                    filesDigest: filesDigest,
                    since: since,
                    calendarKey: calendarKey,
                    pricing: pricing,
                    scan: scan
                )
            }
            return scan
        }
    }

    // MARK: - Paths

    /// `$XDG_DATA_HOME/muse`, else `~/.local/share/muse`.
    var dataDirectory: URL {
        if let raw = environment.value(for: "XDG_DATA_HOME")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        {
            return URL(fileURLWithPath: expandHome(raw))
                .appendingPathComponent("muse", isDirectory: true)
                .standardizedFileURL
        }
        return homeDirectory()
            .appendingPathComponent(".local/share/muse", isDirectory: true)
            .standardizedFileURL
    }

    var sessionsDirectory: URL {
        dataDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    // MARK: - Parse

    /// One priced `model_completed` event. `eventID` is the envelope `id` when present, used to
    /// drop a copied session that replayed the same completion.
    struct Entry: Codable, Sendable, Equatable {
        var eventID: String?
        var timestamp: Date
        var model: String
        var tokens: TokenBreakdown
    }

    static let sessionTailParser = JSONLTailParser<Entry>(parseChunk: { chunk, _ in
        (parseSessionFile(chunk), nil)
    })

    static func parseSessionFile(_ data: Data) -> [Entry] {
        let completedMarker = Data(#""model_completed""#.utf8)
        var entries: [Entry] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: completedMarker) != nil,
                  let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let payload = object["payload"] as? [String: Any],
                  let event = payload["event"] as? [String: Any],
                  event["kind"] as? String == "model_completed",
                  let usage = event["usage"] as? [String: Any],
                  let model = (event["model"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .nilIfEmpty,
                  let timestamp = date(fromRecordedAt: object["recorded_at"]),
                  let tokens = tokenBreakdown(from: usage),
                  tokens.totalTokens > 0
            else { continue }

            entries.append(Entry(
                eventID: (object["id"] as? String)?.nilIfEmpty,
                timestamp: timestamp,
                model: model,
                tokens: tokens
            ))
        }
        return entries
    }

    /// Muse `input_tokens` is the full prompt, including cache buckets. `output_tokens` already
    /// includes reasoning, so reasoning is not added again.
    static func tokenBreakdown(from usage: [String: Any]) -> TokenBreakdown? {
        guard let input = ProviderParse.nonnegativeInt(usage["input_tokens"]),
              let output = ProviderParse.nonnegativeInt(usage["output_tokens"])
        else { return nil }

        let cacheReadRaw = ProviderParse.nonnegativeInt(usage["cache_read_tokens"])
            ?? ProviderParse.nonnegativeInt(usage["cached_tokens"])
            ?? 0
        let cacheWriteRaw = ProviderParse.nonnegativeInt(usage["cache_write_tokens"]) ?? 0
        let cacheRead = min(cacheReadRaw, input)
        let cacheWrite = min(cacheWriteRaw, max(0, input - cacheRead))
        return TokenBreakdown(
            input: input - cacheRead - cacheWrite,
            cacheWrite5m: cacheWrite,
            cacheRead: cacheRead,
            output: output
        )
    }

    /// Muse records unix microseconds. Older or compacted envelopes may use milliseconds or seconds.
    static func date(fromRecordedAt raw: Any?) -> Date? {
        guard let value = ProviderParse.number(raw), value.isFinite, value > 0 else { return nil }
        let seconds: Double
        if value > 100_000_000_000_000_000 { // 1e17: nanoseconds
            seconds = value / 1_000_000_000
        } else if value > 100_000_000_000_000 { // 1e14: microseconds
            seconds = value / 1_000_000
        } else if value > 10_000_000_000 { // 1e10: milliseconds
            seconds = value / 1_000
        } else {
            seconds = value
        }
        return Date(timeIntervalSince1970: seconds)
    }

    static func dedup(_ entries: [Entry]) -> [Entry] {
        var seen: Set<String> = []
        return entries.filter { entry in
            guard let eventID = entry.eventID else { return true }
            return seen.insert(eventID).inserted
        }
    }

    static func aggregate(_ entries: [Entry], since: Date, pricing: ModelPricing) -> LogUsageScan {
        var accumulator = DailyUsageAccumulator()
        var dayKeys = DailyUsageAccumulator.DayKeyCache()
        for entry in entries where entry.timestamp >= since {
            let day = dayKeys.key(for: entry.timestamp)
            guard let cost = pricing.estimatedCostDollars(model: entry.model, tokens: entry.tokens) else {
                accumulator.addUnknownModel(day: day, model: entry.model)
                continue
            }
            accumulator.add(day: day, tokens: entry.tokens.totalTokens, cost: cost, model: entry.model)
        }
        return accumulator.build()
    }

    // MARK: - Discovery

    private static func sessionFiles(under directory: URL, since: Date) -> [JSONLScanning.DiscoveredFile] {
        JSONLScanning.jsonlFiles(under: directory).filter { file in
            file.mtime >= since && URL(fileURLWithPath: file.path).lastPathComponent == "session.jsonl"
        }
    }

    private func expandHome(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return homeDirectory().path + String(path.dropFirst())
    }
}
