import Foundation

/// Builds daily token/cost estimates for Antigravity by scanning local conversation transcripts
/// (`~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl` and
/// `~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl`).
///
/// Discovery lists only the direct conversation subdirectories of each `brain/` root and stats each
/// conversation's `.system_generated/logs/transcript.jsonl` directly, avoiding any recursive walk
/// over scratch files, screenshots, or artifacts. Unchanged transcripts hit `IncrementalJSONLScanner`'s
/// memory/disk cache; active transcripts tail-parse only newly appended bytes while carrying the
/// conversation's `lastModel` so `CHECKPOINT` compaction calls (which emit `model: null`) inherit
/// the conversation's active model.
///
/// Token buckets in Antigravity transcripts are disjoint: `input_tokens` is uncached prompt input,
/// `cache_read_tokens` is cached prompt read input, and `output_tokens` is generated output.
actor AntigravityLogUsageScanner {
    private let homeDirectory: @Sendable () -> URL
    private let rootsOverride: [URL]?
    private let scanner: IncrementalJSONLScanner<Entry>
    private var lastAggregate: (
        revision: Int, filesDigest: Int64, since: Date, calendarKey: String,
        pricing: ModelPricing, scan: LogUsageScan
    )?

    struct Entry: Codable, Sendable, Equatable {
        var timestamp: Date
        var model: String
        var tokens: TokenBreakdown
    }

    private static let sharedScanner = IncrementalJSONLScanner<Entry>(
        logTag: LogTag.plugin("antigravity"),
        persistence: JSONLScanCachePersistence(namespace: "antigravity", schemaVersion: 1)
    )

    static func flushPersistentCacheWrites() async {
        await sharedScanner.flushPendingWrites()
    }

    init(
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        rootsOverride: [URL]? = nil,
        incrementalScanner: IncrementalJSONLScanner<Entry>? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.rootsOverride = rootsOverride
        self.scanner = incrementalScanner ?? Self.sharedScanner
    }

    /// Scan the last `daysBack` days of local Antigravity transcripts. Returns `nil` when no
    /// transcript files exist in the window (spend tiles then read "No data").
    func scan(daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing) async -> LogUsageScan? {
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let roots = brainRoots()
        let cacheIdentity = roots
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
            .sorted()
            .joined(separator: "\n")
        let files = Self.transcriptFiles(under: roots, since: since)
        guard !files.isEmpty else {
            _ = await scanner.items(
                from: [], since: since, cacheIdentity: cacheIdentity, tailParser: Self.tailParser
            )
            lastAggregate = nil
            return nil
        }

        guard let output = await scanner.output(
            from: files,
            since: since,
            cacheIdentity: cacheIdentity,
            tailParser: Self.tailParser
        ), !Task.isCancelled else {
            return nil
        }

        let filesDigest = JSONLScanning.digest(of: files)
        let calendarKey = DailyUsageAccumulator.calendarMemoKey
        if let memo = lastAggregate,
           memo.revision == output.revision,
           memo.filesDigest == filesDigest,
           memo.since == since,
           memo.calendarKey == calendarKey,
           memo.pricing === pricing {
            return memo.scan
        }

        let scan = Self.aggregate(output.items, since: since, pricing: pricing)
        lastAggregate = (output.revision, filesDigest, since, calendarKey, pricing, scan)
        return scan
    }

    // MARK: - Discovery

    private func brainRoots() -> [URL] {
        if let rootsOverride {
            return rootsOverride
        }
        let geminiDir = homeDirectory().appendingPathComponent(".gemini", isDirectory: true)
        return [
            geminiDir.appendingPathComponent("antigravity-cli/brain", isDirectory: true),
            geminiDir.appendingPathComponent("antigravity/brain", isDirectory: true),
        ]
    }

    /// Direct conversation-level lookup (`<brain>/<conversation>/.system_generated/logs/transcript.jsonl`),
    /// avoiding recursive walks through conversation scratch/artifact folders.
    static func transcriptFiles(under roots: [URL], since: Date) -> [JSONLScanning.DiscoveredFile] {
        let fm = FileManager.default
        let dirKeys: [URLResourceKey] = [.isDirectoryKey]
        let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var seenPaths: Set<String> = []
        var discovered: [JSONLScanning.DiscoveredFile] = []

        for rawRoot in roots {
            let root = rawRoot.resolvingSymlinksInPath()
            guard let conversations = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: dirKeys,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for conversation in conversations {
                guard (try? conversation.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                    continue
                }
                let transcript = conversation
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl", isDirectory: false)
                    .resolvingSymlinksInPath()
                guard let values = try? transcript.resourceValues(forKeys: fileKeys),
                      values.isRegularFile == true
                else { continue }
                let mtime = values.contentModificationDate ?? .distantPast
                guard mtime >= since else { continue }
                let path = transcript.standardizedFileURL.path
                guard seenPaths.insert(path).inserted else { continue }
                discovered.append(JSONLScanning.DiscoveredFile(
                    path: path,
                    size: values.fileSize ?? 0,
                    mtime: mtime
                ))
            }
        }

        return discovered.sorted { $0.path < $1.path }
    }

    // MARK: - Parse

    /// Carries the conversation's most recently observed non-empty model slug as UTF-8 bytes across
    /// append-only tail parses so `CHECKPOINT` compaction rows (`model: null`) attribute to it.
    static let tailParser = JSONLTailParser<Entry>(parseChunk: { chunk, state in
        let priorModel = state.flatMap { String(data: $0, encoding: .utf8)?.nilIfEmpty }
        let (entries, lastModel) = parseTranscriptChunk(chunk, priorModel: priorModel)
        return (entries, lastModel.map { Data($0.utf8) })
    })

    static func parseTranscriptChunk(_ data: Data, priorModel: String? = nil) -> (entries: [Entry], lastModel: String?) {
        let tokenMarker = Data(#"_tokens""#.utf8)
        let modelMarker = Data(#""model""#.utf8)
        var lastModel = priorModel
        var entries: [Entry] = []

        for line in data.split(separator: UInt8(ascii: "\n")) {
            let hasTokens = line.range(of: tokenMarker) != nil
            let hasModel = line.range(of: modelMarker) != nil
            guard hasTokens || hasModel else { continue }

            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                continue
            }

            let explicitModel = (object["model"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
            if let explicitModel {
                lastModel = explicitModel
            }

            guard hasTokens else { continue }
            if (object["status"] as? String)?.uppercased() == "RUNNING" { continue }

            guard let model = explicitModel ?? lastModel,
                  let createdAt = object["created_at"] as? String,
                  let timestamp = RunwayISO8601.date(from: createdAt),
                  let tokens = tokenBreakdown(from: object),
                  tokens.totalTokens > 0
            else { continue }

            entries.append(Entry(timestamp: timestamp, model: model, tokens: tokens))
        }

        return (entries, lastModel)
    }

    /// Antigravity transcripts record uncached `input_tokens` and `cache_read_tokens` as disjoint
    /// counts, plus `output_tokens`.
    static func tokenBreakdown(from object: [String: Any]) -> TokenBreakdown? {
        let rawInput = ProviderParse.nonnegativeInt(object["input_tokens"])
        let rawCacheRead = ProviderParse.nonnegativeInt(object["cache_read_tokens"])
        let rawCacheWrite = ProviderParse.nonnegativeInt(object["cache_write_tokens"])
            ?? ProviderParse.nonnegativeInt(object["cache_creation_input_tokens"])
        let rawOutput = ProviderParse.nonnegativeInt(object["output_tokens"])
        guard rawInput != nil || rawCacheRead != nil || rawCacheWrite != nil || rawOutput != nil else {
            return nil
        }
        return TokenBreakdown(
            input: rawInput ?? 0,
            cacheWrite5m: rawCacheWrite ?? 0,
            cacheRead: rawCacheRead ?? 0,
            output: rawOutput ?? 0
        )
    }

    // MARK: - Aggregation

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
}
