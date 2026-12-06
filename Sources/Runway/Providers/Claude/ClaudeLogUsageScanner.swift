import Foundation

/// Builds daily token and cost estimates for Claude from local session logs
/// (`<config dir>/projects/**/*.jsonl`).
///
/// - Roots: `CLAUDE_CONFIG_DIR` (comma-separated config or `projects/` dirs), else
///   `$XDG_CONFIG_HOME/claude` and `~/.claude`, plus Cowork session sandboxes.
/// - Validation: requires `"usage":{`, valid timestamp, semver-ish `version`, non-empty ids/model,
///   and no `null` in consumed schema fields.
/// - Dedup: keyed by `(message.id, requestId)` plus sidechain replay detection on `message.id`
///   (prefers non-sidechain, then larger token total, then presence of `speed`).
/// - Iterations: only `advisor_message` iterations emit extra entries under their own model.
/// - Cost: uses carried `costUSD` when present, otherwise prices tokens via `ModelPricing`.
///
/// Runs off the main actor with incremental per-file caching by path, size, and mtime.
actor ClaudeLogUsageScanner {
    private let environment: EnvironmentReading
    private let homeDirectory: @Sendable () -> URL
    private let scanner: IncrementalJSONLScanner<Entry>
    /// Scoped provider instances pass their stable parse-source identity here. Account or time filters
    /// over the same physical roots pass the same value to share whole-file records.
    private let cacheIdentityOverride: String?
    /// Extra account cards pin the scan to their own config dirs, bypassing standard root resolution.
    private let rootsOverride: [URL]?
    /// Same-account custom config dirs appended to the default card's standard roots.
    private let additionalRoots: [URL]
    /// The last scan's dedup + aggregation, reused when nothing changed: same scan revision, same
    /// discovered files, same window start, the same calendar configuration (day keys are
    /// local-calendar), and the same (immutable) pricing snapshot instance. The pricing object is
    /// retained so instance identity can't be recycled to a new snapshot.
    private var lastAggregate: (
        revision: Int, filesDigest: Int64, since: Date, calendarKey: String,
        pricing: ModelPricing, scan: LogUsageScan
    )?
    private(set) var aggregateMemoHitsForTesting = 0

    /// One parsed usage line. Token buckets are pre-normalized into `TokenBreakdown`; dedup fields
    /// ride along so the global dedup pass can run over cached entries.
    struct Entry: Codable, Sendable, Equatable {
        var timestamp: Date
        var tokens: TokenBreakdown
        var messageID: String?
        var requestID: String?
        var isSidechain: Bool = false
        /// The line carried a `speed` field at all (dedup tiebreaker); `tokens.isFast` says it was "fast".
        var hasSpeed: Bool = false
        var costUSD: Double?
        /// `nil` when the line has no model or the placeholder `<synthetic>` (tokens count, cost is $0).
        var model: String?
    }

    /// Cards that read the same Claude home share one actor, so the first scan populates both the
    /// in-memory and disk caches and the rest reuse it. Tests inject an isolated memory-only scanner.
    private static let sharedScanner = IncrementalJSONLScanner<Entry>(
        logTag: LogTag.plugin("claude"),
        // v2: accept records whose nested `usage.iterations[].model` is null. Cached parses from
        // v1 silently dropped them, so every file must re-parse once.
        persistence: JSONLScanCachePersistence(namespace: "claude", schemaVersion: 2)
    )

    static func flushPersistentCacheWrites() async {
        await sharedScanner.flushPendingWrites()
    }

    init(
        environment: EnvironmentReading = ProcessEnvironmentReader(),
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        incrementalScanner: IncrementalJSONLScanner<Entry>? = nil,
        cacheIdentityOverride: String? = nil,
        rootsOverride: [URL]? = nil,
        additionalRoots: [URL] = []
    ) {
        precondition(cacheIdentityOverride?.isEmpty != true)
        // A scoped root set must carry its own parse-source identity, or its cache records would
        // collide with the default card's under the standard identity.
        precondition(rootsOverride == nil || cacheIdentityOverride != nil)
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.scanner = incrementalScanner ?? Self.sharedScanner
        self.cacheIdentityOverride = cacheIdentityOverride
        self.rootsOverride = rootsOverride
        self.additionalRoots = additionalRoots
    }

    /// Scan the last `daysBack` days of Claude logs. Returns `nil` when no Claude data directory or
    /// no log files exist (the spend tiles then render "No data"); returns an empty series when logs
    /// exist but have no usage in the window.
    func scan(daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing) async -> LogUsageScan? {
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let cacheIdentity = parseCacheIdentity()
        let roots = claudeRoots()
        guard !roots.isEmpty else {
            _ = await scanner.items(
                from: [], since: since, cacheIdentity: cacheIdentity, tailParser: Self.tailParser
            )
            return nil
        }

        let files = Self.usageFiles(under: roots)
        guard !files.isEmpty else {
            _ = await scanner.items(
                from: [], since: since, cacheIdentity: cacheIdentity, tailParser: Self.tailParser
            )
            return nil
        }

        // Most 5-minute refreshes find nothing changed; check before copying tens of thousands of
        // cached entries out of the scanner actor. Capture the matching memo before the await so a
        // re-entrant scan with a different window or pricing cannot replace it underneath us.
        let filesDigest = JSONLScanning.digest(of: files)
        let calendarKey = DailyUsageAccumulator.calendarMemoKey
        let matchedMemo = lastAggregate.flatMap { memo in
            memo.since == since && memo.calendarKey == calendarKey && memo.pricing === pricing
                ? memo : nil
        }
        guard let result = await scanner.outputIfChanged(
            from: files,
            since: since,
            cacheIdentity: cacheIdentity,
            filesDigest: filesDigest,
            matchingRevision: matchedMemo?.revision,
            matchingDigest: matchedMemo?.filesDigest,
            tailParser: Self.tailParser
        ), !Task.isCancelled else { return nil }

        switch result {
        case .unchanged:
            if let matchedMemo {
                aggregateMemoHitsForTesting += 1
                return matchedMemo.scan
            }
            return nil
        case .updated(let output):
            // Entries come back concatenated in path-sorted file order, so dedup's keep-first is deterministic.
            let scan = Self.aggregate(entries: Self.dedup(output.items), since: since, pricing: pricing)
            lastAggregate = (output.revision, filesDigest, since, calendarKey, pricing, scan)
            return scan
        }
    }

    /// Stable source configuration identity rather than the discovered root list: Cowork adds session
    /// roots over time, and a new session must extend the same cache instead of cold-parsing every old
    /// file. Scoped root overrides pass an explicit identity so distinct homes stay partitioned.
    private func parseCacheIdentity() -> String {
        if let cacheIdentityOverride { return cacheIdentityOverride }
        let home = homeDirectory().resolvingSymlinksInPath().path
        let configuredRoots: [URL]
        if let raw = environment.value(for: "CLAUDE_CONFIG_DIR")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            configuredRoots = raw.split(separator: ",").compactMap { part in
                let value = part.trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { return nil }
                var url = URL(fileURLWithPath: expandHome(value))
                if url.lastPathComponent == "projects" { url.deleteLastPathComponent() }
                return url
            }
        } else {
            let homeURL = homeDirectory()
            let xdg = environment.value(for: "XDG_CONFIG_HOME")?.nilIfEmpty
                .map { URL(fileURLWithPath: expandHome($0)) }
                ?? homeURL.appendingPathComponent(".config")
            configuredRoots = [
                xdg.appendingPathComponent("claude"),
                homeURL.appendingPathComponent(".claude"),
            ]
        }
        let roots = Set(configuredRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
            .sorted()
            .joined(separator: "\n")
        return "home=\(home)\nroots=\(roots)"
    }

    // MARK: - Root and file discovery

    /// Claude config directories containing a `projects/` folder: `CLAUDE_CONFIG_DIR` entries when
    /// set (logging if none are valid), else `$XDG_CONFIG_HOME/claude` and `~/.claude`. Cowork
    /// session sandboxes are always appended because they live under the desktop app container.
    private func claudeRoots() -> [URL] {
        var roots: [URL] = []
        var seen: Set<String> = []

        func addIfValid(_ url: URL) {
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent("projects").path),
                  seen.insert(url.path).inserted
            else { return }
            roots.append(url)
        }

        // A scoped card scans only its own config dirs (Cowork sandboxes belong to the default card).
        if let rootsOverride {
            for root in rootsOverride { addIfValid(root) }
            return roots
        }

        if let raw = environment.value(for: "CLAUDE_CONFIG_DIR")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            for part in raw.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
                var url = URL(fileURLWithPath: expandHome(part))
                // Accept the `projects/` directory itself as an alias for its parent config dir.
                if url.lastPathComponent == "projects", FileManager.default.fileExists(atPath: url.path) {
                    url.deleteLastPathComponent()
                }
                addIfValid(url)
            }
            if roots.isEmpty {
                AppLog.warn(LogTag.plugin("claude"), "CLAUDE_CONFIG_DIR is set but contains no Claude data directory with projects/: \(raw)")
            }
        } else {
            let home = homeDirectory()
            let xdg = environment.value(for: "XDG_CONFIG_HOME")?.nilIfEmpty.map { URL(fileURLWithPath: expandHome($0)) }
                ?? home.appendingPathComponent(".config")
            addIfValid(xdg.appendingPathComponent("claude"))
            addIfValid(home.appendingPathComponent(".claude"))
        }

        for sandbox in Self.coworkClaudeDirs(home: homeDirectory()) {
            addIfValid(sandbox)
        }
        // Same-account custom config dirs (default card only): the user's own spend in a side home.
        for root in additionalRoots {
            addIfValid(root)
        }
        return roots
    }

    /// The `.claude` dirs Cowork (the Claude desktop app's agent mode) creates, one per session,
    /// under `~/Library/Application Support/Claude/local-agent-mode-sessions/<group>/<sub>/local_*`
    /// (plus an `agent/local_*` variant one level deeper). Each holds the same `projects/**/*.jsonl`
    /// session logs as `~/.claude`, so they scan as additional roots. The walk is bounded to those
    /// known levels — session dirs contain full sandbox homes we must not recurse into.
    private static func coworkClaudeDirs(home: URL) -> [URL] {
        let base = home
            .appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions")

        func subdirectories(of url: URL) -> [URL] {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            )) ?? []
            return contents.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
        }

        var dirs: [URL] = []
        for group in subdirectories(of: base) {
            for sub in subdirectories(of: group) {
                var sessions = subdirectories(of: sub)
                for holder in sessions where holder.lastPathComponent == "agent" {
                    sessions.append(contentsOf: subdirectories(of: holder))
                }
                for session in sessions {
                    dirs.append(session.appendingPathComponent(".claude"))
                }
            }
        }
        return dirs.sorted { $0.path < $1.path }
    }

    /// Every `*.jsonl` under each root's `projects/`, path-sorted for deterministic keep-first dedup.
    private static func usageFiles(under roots: [URL]) -> [JSONLScanning.DiscoveredFile] {
        roots
            .flatMap { JSONLScanning.jsonlFiles(under: $0.appendingPathComponent("projects")) }
            .sorted { $0.path < $1.path }
    }

    // MARK: - Line parsing

    /// Chunk-resumable parse for the incremental scanner. Claude usage lines are self-contained,
    /// so the parser is stateless and an appended tail parses with no carried state.
    static let tailParser = JSONLTailParser<Entry>(parseChunk: { chunk, _ in
        (items: parseFile(chunk), state: nil)
    })

    /// Parse every usage line of one session file. Entries keep their raw timestamps — the date
    /// window is applied at aggregation so a cached parse stays valid as the window slides.
    static func parseFile(_ data: Data) -> [Entry] {
        let marker = Data(#""usage":{"#.utf8)
        var entries: [Entry] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: marker) != nil else { continue }
            entries.append(contentsOf: parseEntries(line))
        }
        return entries
    }

    /// Decodes one JSONL line into an `Entry`. Requires numeric `input_tokens`/`output_tokens`;
    /// malformed or invalid lines are skipped.
    static func parseLine(_ data: Data) -> Entry? {
        parseEntries(data).first
    }

    /// Emits the top-level usage as the main-model entry plus one additional entry per
    /// `advisor_message` iteration; other iteration types are already included in the parent total.
    private static func parseEntries(_ data: Data) -> [Entry] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let timestampRaw = object["timestamp"] as? String,
              let timestamp = RunwayISO8601.date(from: timestampRaw),
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              !hasUnsupportedNullField(object, message: message, usage: usage),
              let parsedUsage = tokenBreakdown(from: usage),
              isValidEntry(object, message: message)
        else { return [] }

        let model = (message["model"] as? String).flatMap { $0 == "<synthetic>" ? nil : $0 }
        let parent = Entry(
            timestamp: timestamp,
            tokens: parsedUsage.tokens,
            messageID: message["id"] as? String,
            requestID: object["requestId"] as? String,
            isSidechain: object["isSidechain"] as? Bool ?? false,
            hasSpeed: parsedUsage.hasSpeed,
            costUSD: (object["costUSD"] as? NSNumber)?.doubleValue,
            model: model
        )

        guard let iterations = usage["iterations"] as? [[String: Any]] else { return [parent] }

        var entries = [parent]
        var advisorIndex = 0
        for iteration in iterations {
            guard iteration["type"] as? String == "advisor_message",
                  let advisorModel = iteration["model"] as? String,
                  !advisorModel.isEmpty,
                  let advisorUsage = tokenBreakdown(from: iteration)
            else { continue }

            entries.append(Entry(
                timestamp: parent.timestamp,
                tokens: advisorUsage.tokens,
                messageID: parent.messageID.map { "\($0):advisor:\(advisorIndex)" },
                requestID: parent.requestID,
                isSidechain: parent.isSidechain,
                hasSpeed: advisorUsage.hasSpeed,
                costUSD: nil,
                model: advisorModel
            ))
            advisorIndex += 1
        }
        return entries
    }

    private static func tokenBreakdown(
        from usage: [String: Any]
    ) -> (tokens: TokenBreakdown, hasSpeed: Bool)? {
        guard let input = usage["input_tokens"] as? NSNumber,
              let output = usage["output_tokens"] as? NSNumber
        else { return nil }

        // Skip unrecognized `speed` values as unknown log shapes.
        let speed = usage["speed"] as? String
        if let speed, speed != "fast", speed != "standard" { return nil }

        // Cache writes: the 5m/1h split when present (1h bills at 2x input), else the legacy
        // aggregate `cache_creation_input_tokens` treated as all-5m.
        var cacheWrite5m = 0
        var cacheWrite1h = 0
        if let cacheCreation = usage["cache_creation"] as? [String: Any] {
            cacheWrite5m = (cacheCreation["ephemeral_5m_input_tokens"] as? NSNumber)?.intValue ?? 0
            cacheWrite1h = (cacheCreation["ephemeral_1h_input_tokens"] as? NSNumber)?.intValue ?? 0
        } else {
            cacheWrite5m = (usage["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
        }

        return (TokenBreakdown(
            input: input.intValue,
            cacheWrite5m: cacheWrite5m,
            cacheWrite1h: cacheWrite1h,
            cacheRead: (usage["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0,
            output: output.intValue,
            isFast: speed == "fast"
        ), speed != nil)
    }

    /// Rejects non-semver `version` values (foreign log formats) and present-but-empty ids/model.
    private static func isValidEntry(_ object: [String: Any], message: [String: Any]) -> Bool {
        if let version = object["version"] as? String, !isSemverPrefix(version) { return false }
        for value in [object["sessionId"], object["requestId"], message["id"], message["model"]] {
            if let text = value as? String, text.isEmpty { return false }
        }
        return true
    }

    /// `digits.digits.digit…` — accepts "1.0.24" and pre-release suffixes, rejects e.g. "unknown".
    static func isSemverPrefix(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        var index = 0
        func digits() -> Bool {
            let start = index
            while index < bytes.count, bytes[index].isASCIIDigit { index += 1 }
            return index > start
        }
        guard digits(), index < bytes.count, bytes[index] == UInt8(ascii: ".") else { return false }
        index += 1
        guard digits(), index < bytes.count, bytes[index] == UInt8(ascii: ".") else { return false }
        index += 1
        return index < bytes.count && bytes[index].isASCIIDigit
    }

    private static let topLevelNonNullFields = [
        "cwd", "costUSD", "version", "sessionId", "requestId", "isApiErrorMessage"
    ]
    private static let messageNonNullFields = ["id", "model"]
    private static let usageNonNullFields = [
        "speed", "cache_read_input_tokens", "cache_creation_input_tokens"
    ]

    /// Rejects explicit `null` in consumed schema fields (scoped to top level, `message`, and
    /// `message.usage` so unrelated nested fields like `usage.iterations[].model` do not reject the record).
    private static func hasUnsupportedNullField(
        _ object: [String: Any], message: [String: Any], usage: [String: Any]
    ) -> Bool {
        for field in topLevelNonNullFields where object[field] is NSNull { return true }
        for field in messageNonNullFields where message[field] is NSNull { return true }
        for field in usageNonNullFields where usage[field] is NSNull { return true }
        return false
    }

    // MARK: - Deduplication

    private struct ExactKey: Hashable {
        var messageID: String
        var requestID: String?
    }

    /// Drops replayed usage lines. Keyed by `(message.id, requestId)`, with a secondary `message.id`
    /// index to catch sidechain replays under a new request id. Entries without a message id are kept.
    static func dedup(_ entries: [Entry]) -> [Entry] {
        var deduped: [Entry] = []
        var exactIndex: [ExactKey: Int] = [:]
        var messageIndex: [String: [Int]] = [:]

        for entry in entries {
            guard let messageID = entry.messageID else {
                deduped.append(entry)
                continue
            }
            let key = ExactKey(messageID: messageID, requestID: entry.requestID)
            let collision = exactIndex[key] ?? messageIndex[messageID]?.first(where: { index in
                entry.isSidechain || deduped[index].isSidechain
            })

            if let index = collision {
                if shouldReplace(candidate: entry, existing: deduped[index]) {
                    let old = deduped[index]
                    if let oldID = old.messageID {
                        exactIndex.removeValue(forKey: ExactKey(messageID: oldID, requestID: old.requestID))
                    }
                    deduped[index] = entry
                    exactIndex[key] = index
                }
                continue
            }

            let index = deduped.count
            deduped.append(entry)
            exactIndex[key] = index
            messageIndex[messageID, default: []].append(index)
        }
        return deduped
    }

    /// Preference order on a duplicate: the non-sidechain (parent) entry, then the larger token
    /// total, then the entry that carries a `speed` field (richer log shape).
    static func shouldReplace(candidate: Entry, existing: Entry) -> Bool {
        if candidate.isSidechain != existing.isSidechain {
            return existing.isSidechain
        }
        let candidateTotal = candidate.tokens.totalTokens
        let existingTotal = existing.tokens.totalTokens
        if candidateTotal != existingTotal {
            return candidateTotal > existingTotal
        }
        return candidate.hasSpeed && !existing.hasSpeed
    }

    // MARK: - Aggregation

    /// Bucket deduplicated entries into local calendar days. Cost mode "auto": a line's `costUSD`
    /// when present, else tokens priced through `pricing`.
    ///
    /// Entries that can't be priced (an unknown model, or unattributed tokens with no carried cost)
    /// are excluded from every displayed total — tokens, dollars, the trend, and the model breakdown —
    /// because mixing measured tokens with unpriceable ones makes the figures incoherent. An unknown
    /// model's name lands in `unknownModelsByDay` (the tile's warning triangle), the only place
    /// unpriceable usage surfaces.
    static func aggregate(entries: [Entry], since: Date, pricing: ModelPricing) -> LogUsageScan {
        var accumulator = DailyUsageAccumulator()
        var dayKeys = DailyUsageAccumulator.DayKeyCache()
        // Model slugs repeat across tens of thousands of entries; trim and resolve rates once per
        // raw slug instead of per entry. One trimmed slug for pricing, the unknown-model warning,
        // and the breakdown key alike — diverging spellings would let the warning triangle and the
        // hover panel disagree.
        var modelContexts: [String: (trimmed: String?, rates: ModelRates?)] = [:]

        for entry in entries where entry.timestamp >= since {
            let day = dayKeys.key(for: entry.timestamp)
            let context: (trimmed: String?, rates: ModelRates?)
            if let raw = entry.model {
                if let cached = modelContexts[raw] {
                    context = cached
                } else {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    context = (trimmed, trimmed.flatMap { pricing.resolve(model: $0) })
                    modelContexts[raw] = context
                }
            } else {
                context = (nil, nil)
            }
            let modelName = context.trimmed ?? ModelUsageEntry.unattributedModelName

            let cost: Double
            if let carried = entry.costUSD {
                cost = carried
            } else if let rates = context.rates {
                cost = rates.costDollars(for: entry.tokens)
            } else {
                if let model = context.trimmed, entry.tokens.totalTokens > 0 {
                    accumulator.addUnknownModel(day: day, model: model)
                }
                continue
            }

            accumulator.add(day: day, tokens: entry.tokens.totalTokens, cost: cost, model: modelName)
        }

        return accumulator.build()
    }
}

private extension UInt8 {
    var isASCIIDigit: Bool { self >= UInt8(ascii: "0") && self <= UInt8(ascii: "9") }
}
