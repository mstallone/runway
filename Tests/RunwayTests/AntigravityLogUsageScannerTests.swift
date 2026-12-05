import Foundation
import XCTest
@testable import Runway

final class AntigravityLogUsageScannerTests: XCTestCase {

    func testParseTranscriptDisjointTokensCheckpointInheritanceAndStatusFilter() throws {
        let jsonl = """
        {"type":"USER_INPUT","status":"DONE","created_at":"2026-12-04T10:00:00Z","content":"hello"}
        {"type":"PLANNER_RESPONSE","status":"RUNNING","model":"gemini-4-neon-high","input_tokens":500,"cache_read_tokens":0,"output_tokens":50,"created_at":"2026-12-04T10:00:05Z"}
        {"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-high","input_tokens":2000,"cache_read_tokens":8000,"output_tokens":500,"created_at":"2026-12-04T10:00:10Z"}
        {"type":"PLANNER_RESPONSE","status":"CANCELED","model":"gemini-4-neon-high","input_tokens":1000,"cache_read_tokens":10000,"output_tokens":200,"created_at":"2026-12-04T10:01:00Z"}
        {"type":"CHECKPOINT","status":"DONE","model":null,"input_tokens":3000,"cache_read_tokens":50000,"output_tokens":1000,"created_at":"2026-12-04T10:05:00Z"}
        """

        let (entries, lastModel) = AntigravityLogUsageScanner.parseTranscriptChunk(Data(jsonl.utf8))

        XCTAssertEqual(lastModel, "gemini-4-neon-high")
        XCTAssertEqual(entries.count, 3, "RUNNING and non-token rows are skipped; DONE, CANCELED, and CHECKPOINT count")
        XCTAssertEqual(entries[0].tokens, TokenBreakdown(input: 2000, cacheWrite5m: 0, cacheRead: 8000, output: 500))
        XCTAssertEqual(entries[0].tokens.totalTokens, 10_500)
        XCTAssertEqual(entries[1].tokens.totalTokens, 11_200)
        XCTAssertEqual(entries[2].model, "gemini-4-neon-high", "CHECKPOINT inherits the conversation's active model")
        XCTAssertEqual(entries[2].tokens.totalTokens, 54_000)
    }

    func testIncrementalTailParseCarriesLastModelAcrossAppends() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-tail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let logsDir = root.appendingPathComponent("conv-a/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")

        let now = try XCTUnwrap(RunwayISO8601.date(from: "2026-12-04T20:00:00Z"))
        let firstPart = """
        {"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-high","input_tokens":1000,"cache_read_tokens":4000,"output_tokens":500,"created_at":"2026-12-04T18:00:00Z"}
        """ + "\n"
        try firstPart.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let scanner = AntigravityLogUsageScanner(
            rootsOverride: [root],
            incrementalScanner: IncrementalJSONLScanner(logTag: LogTag.plugin("antigravity-test"))
        )
        let pricing = await makeBundledPricing()

        let rawFirst = await scanner.scan(daysBack: 30, now: now, pricing: pricing)
        let firstScan = try XCTUnwrap(rawFirst)
        XCTAssertEqual(firstScan.series.daily.first?.totalTokens, 5_500)

        // Append a CHECKPOINT row with model: null — tail parse must inherit gemini-4-neon-high.
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        let appended = """
        {"type":"CHECKPOINT","status":"DONE","model":null,"input_tokens":500,"cache_read_tokens":5000,"output_tokens":300,"created_at":"2026-12-04T18:10:00Z"}
        """ + "\n"
        try handle.write(contentsOf: Data(appended.utf8))
        try handle.close()

        let rawSecond = await scanner.scan(daysBack: 30, now: now, pricing: pricing)
        let secondScan = try XCTUnwrap(rawSecond)
        XCTAssertEqual(secondScan.series.daily.first?.totalTokens, 11_300)
        XCTAssertTrue(secondScan.unknownModelsByDay.isEmpty)
    }

    func testDiscoveryIgnoresTranscriptFullAndScratchFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-disc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let logsDir = root.appendingPathComponent("conv-1/.system_generated/logs", isDirectory: true)
        let scratchDir = root.appendingPathComponent("conv-1/scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)

        let transcript = logsDir.appendingPathComponent("transcript.jsonl")
        try "{}".write(to: transcript, atomically: true, encoding: .utf8)
        try "{}".write(to: logsDir.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)
        try "{}".write(to: scratchDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let discovered = AntigravityLogUsageScanner.transcriptFiles(under: [root], since: .distantPast)
        XCTAssertEqual(discovered.map(\.path), [transcript.resolvingSymlinksInPath().standardizedFileURL.path])
    }

    func testBundledPricingResolvesGemini4EffortVariantsAndFlagsUnknownModels() async throws {
        let pricing = await makeBundledPricing()
        for slug in [
            "gemini-4-neon-high",
            "gemini-4-neon",
            "gemini-4-carbon-xhigh",
            "gemini-4-argon-low",
            "gemini-4-hydrogen-medium",
        ] {
            XCTAssertNotNil(pricing.resolve(model: slug), "expected bundled pricing for \(slug)")
        }

        let now = try XCTUnwrap(RunwayISO8601.date(from: "2026-12-04T20:00:00Z"))
        let scan = AntigravityLogUsageScanner.aggregate(
            [
                .init(
                    timestamp: now,
                    model: "gemini-4-neon-high",
                    tokens: TokenBreakdown(input: 1_000_000, cacheWrite5m: 0, cacheRead: 0, output: 0)
                ),
                .init(
                    timestamp: now,
                    model: "mystery-model-9",
                    tokens: TokenBreakdown(input: 500, cacheWrite5m: 0, cacheRead: 0, output: 100)
                ),
            ],
            since: JSONLScanning.sinceDate(daysBack: 30, now: now),
            pricing: pricing
        )

        let today = DailyUsageAccumulator.dayKey(from: now)
        XCTAssertEqual(scan.series.daily.first?.totalTokens, 1_000_000)
        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 3.0, accuracy: 0.01)
        XCTAssertEqual(scan.unknownModelsByDay[today], ["mystery-model-9"])
    }

    private func makeBundledPricing() async -> ModelPricing {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-pricing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModelPricingStore(
            http: RoutingHTTPClient(handler: { _ in throw URLError(.notConnectedToInternet) }),
            cacheDirectory: dir
        )
        return await store.current()
    }
}
