import Foundation

/// Scans pi session logs into per-day token/cost series for folding into underlying provider cards.
/// Uses pi's carried `usage.cost.total` when positive, otherwise prices tokens through the caller's
/// estimator or shared `ModelPricing`. Shared across consuming providers with incremental tail
/// caching by path, size, and mtime, plus deduplicated-entry and per-card aggregate memoization.
actor PiUsageScanner {
    /// How a card prices a pi request that carries no cost of its own. Providers with their own
    /// request rules (Codex's long-context and priority tiers) supply their estimator; the rest use
    /// the shared pricing engine.
    typealias CostEstimator = @Sendable (String, TokenBreakdown) -> Double?

    static let shared = PiUsageScanner()

    private let environment: EnvironmentReading
    private let homeDirectory: @Sendable () -> URL
    private let scanner: IncrementalJSONLScanner<Entry>
    private var dedupCache: (cacheIdentity: String, revision: Int, filesDigest: Int64, entries: [Entry])?
    private var aggregateMemoByCard: [String: (
        cacheIdentity: String,
        revision: Int,
        filesDigest: Int64,
        since: Date,
        calendarKey: String,
        pricing: ModelPricing,
        scan: LogUsageScan?
    )] = [:]

    private static let sharedScanner = IncrementalJSONLScanner<Entry>(
        logTag: LogTag.plugin("pi"),
        persistence: JSONLScanCachePersistence(namespace: "pi", schemaVersion: 2)
    )

    static func flushPersistentCacheWrites() async {
        await sharedScanner.flushPendingWrites()
    }

    init(
        environment: EnvironmentReading = ProcessEnvironmentReader(),
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        incrementalScanner: IncrementalJSONLScanner<Entry>? = nil
    ) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.scanner = incrementalScanner ?? Self.sharedScanner
    }

    /// One parsed assistant-message usage line. Raw timestamp is kept so a cached parse stays valid as
    /// the window slides; `cardID` is resolved at parse time so aggregation is a cheap filter.
    struct Entry: Codable, Sendable, Equatable {
        var id: String?
        var timestamp: Date
        var cardID: String
        var model: String
        /// pi's own `usage.cost.total`, used directly when > 0; nil/0 falls through to engine pricing.
        var carriedCost: Double?
        /// The token buckets, for pricing the fall-through case.
        var tokens: TokenBreakdown
        /// pi's reported `usage.totalTokens`, shown as the row's token count (matches pi's own footer).
        var reportedTotalTokens: Int
    }

    /// Stateless chunk-resumable parser so active append-only pi sessions parse only appended bytes.
    static let tailParser = JSONLTailParser<Entry>(parseChunk: { chunk, _ in
        (items: parseFile(chunk), state: nil)
    })

    /// Scan the last `daysBack` days of pi logs for one card. Returns nil when pi's sessions directory
    /// has no log files at all, so a provider with no pi usage folds in nothing.
    func scan(
        cardID: String, daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing,
        estimateCost: CostEstimator? = nil
    ) async -> LogUsageScan? {
        let directory = PiPaths.sessionsDirectory(environment: environment, homeDirectory: homeDirectory())
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let cacheIdentity = directory.resolvingSymlinksInPath().path
        let files = JSONLScanning.jsonlFiles(under: directory)
        guard !files.isEmpty else {
            _ = await scanner.items(
                from: [], since: since, cacheIdentity: cacheIdentity, tailParser: Self.tailParser
            )
            dedupCache = nil
            aggregateMemoByCard.removeAll()
            return nil
        }

        let filesDigest = JSONLScanning.digest(of: files)
        let matchingCache = dedupCache.flatMap {
            $0.cacheIdentity == cacheIdentity ? $0 : nil
        }
        guard let result = await scanner.outputIfChanged(
            from: files,
            since: since,
            cacheIdentity: cacheIdentity,
            filesDigest: filesDigest,
            matchingRevision: matchingCache?.revision,
            matchingDigest: matchingCache?.filesDigest,
            tailParser: Self.tailParser
        ), !Task.isCancelled else { return nil }

        let revision: Int
        let deduped: [Entry]
        switch result {
        case .unchanged(let rev):
            revision = rev
            deduped = matchingCache?.entries ?? []
        case .updated(let output):
            revision = output.revision
            deduped = Self.dedup(output.items)
            dedupCache = (cacheIdentity, revision, filesDigest, deduped)
            aggregateMemoByCard.removeAll()
        }

        let calendarKey = DailyUsageAccumulator.calendarMemoKey
        // Memoize aggregate scans using the default shared `ModelPricing`; callers supplying a
        // custom `estimateCost` closure still skip file re-parsing and dedup via `dedupCache`.
        if estimateCost == nil,
           let memo = aggregateMemoByCard[cardID],
           memo.cacheIdentity == cacheIdentity,
           memo.revision == revision,
           memo.filesDigest == filesDigest,
           memo.since == since,
           memo.calendarKey == calendarKey,
           memo.pricing === pricing
        {
            return memo.scan
        }

        let rawScan = Self.aggregate(
            entries: deduped, cardID: cardID, since: since, pricing: pricing,
            estimateCost: estimateCost
        )
        let scan: LogUsageScan? = (rawScan.series.daily.isEmpty && rawScan.unknownModelsByDay.isEmpty) ? nil : rawScan
        if estimateCost == nil {
            aggregateMemoByCard[cardID] = (
                cacheIdentity, revision, filesDigest, since, calendarKey, pricing, scan
            )
        }
        return scan
    }

    // MARK: - Parsing

    /// Parse every mapped assistant usage line of one session file. Lines for pi providers Runway
    /// doesn't track are dropped here so they never reach aggregation.
    static func parseFile(_ data: Data) -> [Entry] {
        let marker = Data(#""usage""#.utf8)
        var entries: [Entry] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: marker) != nil, let entry = parseLine(line) else { continue }
            entries.append(entry)
        }
        return entries
    }

    static func parseLine(_ data: Data) -> Entry? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["type"] as? String == "message",
              let timestampRaw = object["timestamp"] as? String,
              let timestamp = RunwayISO8601.date(from: timestampRaw),
              let message = object["message"] as? [String: Any],
              message["role"] as? String == "assistant",
              let providerID = message["provider"] as? String,
              let cardID = PiProviderMapping.cardID(forPiProvider: providerID),
              let usage = message["usage"] as? [String: Any],
              // A corrupt count (negative or absurdly large) drops the whole line.
              let input = ProviderParse.tokenCount(usage["input"]),
              let output = ProviderParse.tokenCount(usage["output"]),
              let cacheRead = ProviderParse.tokenCount(usage["cacheRead"]),
              let cacheWrite = ProviderParse.tokenCount(usage["cacheWrite"]),
              let cacheWrite1h = ProviderParse.tokenCount(usage["cacheWrite1h"]),
              let parsedTotal = ProviderParse.tokenCount(usage["totalTokens"])
        else { return nil }

        let tokens = TokenBreakdown(
            input: input,
            cacheWrite5m: max(cacheWrite - cacheWrite1h, 0),
            cacheWrite1h: cacheWrite1h,
            cacheRead: cacheRead,
            output: output
        )
        let reportedTotal = usage["totalTokens"] == nil ? tokens.totalTokens : parsedTotal

        let carriedCost = (usage["cost"] as? [String: Any]).flatMap { ProviderParse.number($0["total"]) }
        return Entry(
            id: object["id"] as? String,
            timestamp: timestamp,
            cardID: cardID,
            model: (message["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            carriedCost: carriedCost,
            tokens: tokens,
            reportedTotalTokens: reportedTotal
        )
    }

    // MARK: - Dedup and aggregation

    /// Drop replayed lines that a forked/cloned session can duplicate under the same message id, keeping
    /// the first occurrence. Lines without an id are always kept.
    static func dedup(_ entries: [Entry]) -> [Entry] {
        var seen: Set<String> = []
        var out: [Entry] = []
        out.reserveCapacity(entries.count)
        for entry in entries {
            if let id = entry.id, !seen.insert(id).inserted { continue }
            out.append(entry)
        }
        return out
    }

    /// Bucket the card's entries into local calendar days. Cost is pi's carried total when it recorded
    /// one, else the tokens priced through `pricing`; a model that can't be priced and carries no cost
    /// is excluded from the totals and surfaced as the tile's unknown-model warning, matching the log
    /// scanners.
    static func aggregate(
        entries: [Entry], cardID: String, since: Date, pricing: ModelPricing,
        estimateCost: CostEstimator? = nil
    ) -> LogUsageScan {
        var ratesByModel: [String: ModelRates?] = [:]
        var accumulator = DailyUsageAccumulator()
        var dayKeys = DailyUsageAccumulator.DayKeyCache()
        for entry in entries where entry.cardID == cardID && entry.timestamp >= since {
            let day = dayKeys.key(for: entry.timestamp)
            let trimmedModel = entry.model.nilIfEmpty
            let modelName = trimmedModel ?? ModelUsageEntry.unattributedModelName

            let cost: Double
            if let carried = entry.carriedCost, carried > 0 {
                cost = carried
            } else if let model = trimmedModel {
                let estimated: Double?
                if let estimateCost {
                    estimated = estimateCost(model, entry.tokens)
                } else {
                    let rates: ModelRates?
                    if let cached = ratesByModel[model] {
                        rates = cached
                    } else {
                        let resolved = pricing.resolve(model: model)
                        ratesByModel[model] = resolved
                        rates = resolved
                    }
                    estimated = rates?.costDollars(for: entry.tokens)
                }
                if let estimated {
                    cost = estimated
                } else {
                    if entry.reportedTotalTokens > 0 {
                        accumulator.addUnknownModel(day: day, model: model)
                    }
                    continue
                }
            } else {
                continue
            }
            accumulator.add(day: day, tokens: entry.reportedTotalTokens, cost: cost, model: modelName)
        }
        return accumulator.build()
    }
}
