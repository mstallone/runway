import Foundation
import XCTest
@testable import Runway

@MainActor
final class ClaudeResetGrantsCadenceTests: XCTestCase {
    func testResetGrantsAreCheckedHourlyAndFirstFailureRetriesNextRefresh() async throws {
        let t0 = date("2026-09-21T12:00:00+00:00")
        let clock = CadenceClock(t0)
        let grantsCalls = CallCounter()
        let httpClient = RoutingHTTPClient { request in
            if request.url.query?.contains("cedar_ember=1") == true {
                if grantsCalls.next() == 1 {
                    return HTTPResponse(statusCode: 503, headers: [:], body: Data())
                }
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {"cedar_ember":{"eligible":true,"grants":[
                  {"id":"g1","resets_left":1,"ends_at":"2026-10-22T16:00:00+00:00"}
                ]}}
                """.utf8))
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
            {"five_hour":{"utilization":30,"resets_at":"2099-01-01T00:00:00.000Z"}}
            """.utf8))
        }
        let provider = makeProvider(httpClient: httpClient, clock: clock)

        // First refresh: grants 503 must not break Session bar, and must not suppress next retry.
        let first = await provider.refresh()
        XCTAssertNotNil(first.line(label: "Session"))
        XCTAssertNil(resetsLine(in: first.lines))

        // 5 minutes later: first failure had no prior answer, so grants retry right away and succeed.
        clock.set(t0.addingTimeInterval(5 * 60))
        let second = await provider.refresh()
        XCTAssertEqual(countAndExpiries(resetsLine(in: second.lines))?.0, 1)

        // 30 minutes after the successful read: within the 1-hour cache window, so no new cedar_ember request is sent.
        clock.set(t0.addingTimeInterval(35 * 60))
        let third = await provider.refresh()
        XCTAssertEqual(countAndExpiries(resetsLine(in: third.lines))?.0, 1)
        XCTAssertEqual(cedarEmberRequests(in: httpClient).count, 2)

        // 65 minutes after the successful read: hourly read runs again.
        clock.set(t0.addingTimeInterval(70 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(cedarEmberRequests(in: httpClient).count, 3)
    }

    func testFirstResetGrants429BacksOffWithoutPollingEveryRefresh() async throws {
        let t0 = date("2026-09-21T12:00:00+00:00")
        let clock = CadenceClock(t0)
        let httpClient = RoutingHTTPClient { request in
            if request.url.query?.contains("cedar_ember=1") == true {
                return HTTPResponse(statusCode: 429, headers: ["retry-after": "5400"], body: Data())
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
            {"five_hour":{"utilization":20,"resets_at":"2099-01-01T00:00:00.000Z"}}
            """.utf8))
        }
        let provider = makeProvider(httpClient: httpClient, clock: clock)

        let first = await provider.refresh()
        XCTAssertNotNil(first.line(label: "Session"))
        XCTAssertNil(resetsLine(in: first.lines))

        // 5 minutes later: must still back off after the 429 (no second cedar_ember request).
        clock.set(t0.addingTimeInterval(5 * 60))
        _ = await provider.refresh()
        // 70 minutes later: Retry-After was 90m (5400s), so still backed off.
        clock.set(t0.addingTimeInterval(70 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(cedarEmberRequests(in: httpClient).count, 1)

        // Past Retry-After (95m): checks again.
        clock.set(t0.addingTimeInterval(95 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(cedarEmberRequests(in: httpClient).count, 2)
    }

    func testLaterResetGrantsFailureKeepsCachedRowPrunesLapsedAndWaitsAnHour() async throws {
        let t0 = date("2026-09-21T12:00:00+00:00")
        let clock = CadenceClock(t0)
        let grantsCalls = CallCounter()
        let httpClient = RoutingHTTPClient { request in
            if request.url.query?.contains("cedar_ember=1") == true {
                if grantsCalls.next() == 1 {
                    return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                    {"cedar_ember":{"eligible":true,"grants":[
                      {"id":"soon","resets_left":1,"ends_at":"2026-09-21T12:30:00+00:00"},
                      {"id":"later","resets_left":1,"ends_at":"2026-10-22T16:00:00+00:00"}
                    ]}}
                    """.utf8))
                }
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
            {"five_hour":{"utilization":20,"resets_at":"2099-01-01T00:00:00.000Z"}}
            """.utf8))
        }
        let provider = makeProvider(httpClient: httpClient, clock: clock)

        let first = await provider.refresh()
        XCTAssertEqual(countAndExpiries(resetsLine(in: first.lines))?.0, 2)

        // 65 minutes later: the hourly refresh gets 503, so the lapsed grant is pruned while the
        // still-live cached grant remains visible and the check backs off for another hour.
        clock.set(t0.addingTimeInterval(65 * 60))
        let second = await provider.refresh()
        let kept = try XCTUnwrap(countAndExpiries(resetsLine(in: second.lines)))
        XCTAssertEqual(kept.0, 1)
        XCTAssertEqual(kept.1, [date("2026-10-22T16:00:00+00:00")])

        // 15 minutes after the failed hourly check: no retry yet.
        clock.set(t0.addingTimeInterval(80 * 60))
        let third = await provider.refresh()
        XCTAssertEqual(countAndExpiries(resetsLine(in: third.lines))?.0, 1)
        XCTAssertEqual(cedarEmberRequests(in: httpClient).count, 2)
    }

    func testCredentialChangeClearsCachedResetGrants() {
        let t0 = date("2026-09-21T12:00:00+00:00")
        var cache = ClaudeLiveUsageCache()
        let firstCreds = ClaudeOAuth(accessToken: "token-a", refreshToken: "refresh-a")
        let secondCreds = ClaudeOAuth(accessToken: "token-b", refreshToken: "refresh-b")
        let line = MetricLine.values(
            label: ClaudeUsageMapper.resetGrantsLabel,
            values: [MetricValue(number: 2, kind: .count, label: "available")]
        )

        let firstState = ClaudeCredentialState(oauth: firstCreds, source: .file, inferenceOnly: false)
        let secondState = ClaudeCredentialState(oauth: secondCreds, source: .file, inferenceOnly: false)

        cache.activate(for: firstState)
        cache.recordResetGrants(line: line, at: t0)
        XCTAssertTrue(cache.freshResetGrants(at: t0.addingTimeInterval(60)).isFresh)
        XCTAssertEqual(cache.freshResetGrants(at: t0.addingTimeInterval(60)).line, line)

        cache.activate(for: secondState)
        XCTAssertNil(cache.resetGrantsCheck)
        XCTAssertFalse(cache.freshResetGrants(at: t0.addingTimeInterval(60)).isFresh)
        XCTAssertNil(cache.freshResetGrants(at: t0.addingTimeInterval(60)).line)
    }

    // MARK: - Helpers

    private func makeProvider(httpClient: RoutingHTTPClient, clock: CadenceClock) -> ClaudeProvider {
        ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
                files: FakeFiles([
                    "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro","scopes":["user:profile"]}}"#
                ]),
                keychain: FakeKeychain(),
                now: { clock.now }
            ),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { clock.now },
            pricing: { TestPricing.bundled }
        )
    }

    private func cedarEmberRequests(in client: RoutingHTTPClient) -> [HTTPRequest] {
        client.requests.filter { $0.url.query?.contains("cedar_ember=1") == true }
    }

    private func resetsLine(in lines: [MetricLine]) -> MetricLine? {
        lines.first { $0.label == ClaudeUsageMapper.resetGrantsLabel }
    }

    private func countAndExpiries(_ line: MetricLine?) -> (Int, [Date])? {
        guard case .values(_, let values, _, let expiries, _, _)? = line,
              let count = values.first?.number
        else { return nil }
        return (Int(count), expiries)
    }

    private func date(_ iso: String) -> Date {
        RunwayISO8601.date(from: iso)!
    }
}

private final class CadenceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) { current = date }

    var now: Date { lock.withLock { current } }
    func set(_ date: Date) { lock.withLock { current = date } }
}
