import os
import XCTest
@testable import Runway

@MainActor
final class ClaudeExtraUsageApplicabilityTests: XCTestCase {
    private nonisolated static let now = RunwayISO8601.date(from: "2026-06-18T12:00:00.000Z")!

    func testDisabledExtraUsageMarksExtraInapplicableAndPreservesOtherDescriptors() async throws {
        let provider = makeProvider(
            provider: ClaudeProvider.makeProvider(id: "claude@work"),
            body: #"{"five_hour":{"utilization":20,"resets_at":"2026-06-18T15:00:00Z"},"extra_usage":{"is_enabled":false}}"#
        )

        let snapshot = await provider.refresh()

        let applicable = try XCTUnwrap(snapshot.applicableMetricIDs)
        XCTAssertFalse(applicable.contains("claude@work.extra"))
        XCTAssertEqual(applicable, Set(provider.widgetDescriptors.map(\.id)).subtracting(["claude@work.extra"]))
    }

    func testEnabledOrAbsentExtraUsageLeavesApplicableMetricIDsNil() async {
        for body in [
            #"{"five_hour":{"utilization":20,"resets_at":"2026-06-18T15:00:00Z"},"extra_usage":{"is_enabled":true,"used_credits":500,"monthly_limit":2000}}"#,
            #"{"five_hour":{"utilization":20,"resets_at":"2026-06-18T15:00:00Z"}}"#
        ] {
            let provider = makeProvider(body: body)
            let snapshot = await provider.refresh()
            XCTAssertNil(snapshot.applicableMetricIDs)
        }
    }

    func testRateLimitedRefreshPreservesDisabledExtraUsageFromLastGoodUsage() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let http = StubClaudeHTTPClient { _ in
            let count = calls.withLock { state -> Int in
                state += 1
                return state
            }
            if count == 1 {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"five_hour":{"utilization":25,"resets_at":"2026-06-18T15:00:00Z"},"extra_usage":{"is_enabled":false}}"#.utf8)
                )
            }
            return HTTPResponse(statusCode: 429, headers: ["retry-after": "60"], body: Data())
        }
        let provider = makeProvider(http: http)

        let live = await provider.refresh()
        XCTAssertFalse(live.applicableMetricIDs?.contains("claude.extra") ?? true)

        let rateLimited = await provider.refresh()
        XCTAssertFalse(rateLimited.applicableMetricIDs?.contains("claude.extra") ?? true)
        XCTAssertTrue(rateLimited.applicableMetricIDs?.contains("claude.session") ?? false)
    }

    func testRateLimitedRefreshPreservesDisabledExtraUsageFromLaunchSnapshot() async {
        let http = StubClaudeHTTPClient { _ in
            HTTPResponse(statusCode: 429, headers: ["retry-after": "60"], body: Data())
        }
        let provider = makeProvider(
            http: http,
            stateFile: #"{"oauthAccount":{"accountUuid":"acct-1","organizationUuid":"org-1"}}"#
        )
        let launchApplicable = Set(provider.widgetDescriptors.map(\.id)).subtracting(["claude.extra"])
        let launchSnapshot = ProviderSnapshot.make(
            provider: provider.provider,
            plan: "Pro",
            lines: [
                .progress(
                    label: "Session",
                    used: 30,
                    limit: 100,
                    format: .percent,
                    resetsAt: Self.now.addingTimeInterval(3600),
                    periodDurationMs: MetricPeriod.sessionMs
                )
            ],
            refreshedAt: Self.now.addingTimeInterval(-60),
            applicableMetricIDs: launchApplicable
        )
        provider.adoptLaunchSnapshot(launchSnapshot, producedByIdentityKey: "acct-1|org-1")

        let rateLimited = await provider.refresh()
        XCTAssertFalse(rateLimited.applicableMetricIDs?.contains("claude.extra") ?? true)
        XCTAssertTrue(rateLimited.applicableMetricIDs?.contains("claude.session") ?? false)
    }

    private func makeProvider(
        provider: Provider = ClaudeProvider.makeProvider(),
        body: String = "{}",
        http: (any HTTPClient)? = nil,
        stateFile: String? = nil
    ) -> ClaudeProvider {
        var fileMap: [String: String] = [
            "/tmp/claude-extra-test/.credentials.json": """
            {
              "claudeAiOauth": {
                "accessToken": "tok-1",
                "refreshToken": "ref-1",
                "expiresAt": 1900000000000,
                "scopes": ["user:profile", "user:inference"],
                "subscriptionType": "pro"
              }
            }
            """
        ]
        if let stateFile {
            fileMap["/tmp/claude-extra-test/.claude.json"] = stateFile
        }
        let files = FakeFiles(fileMap)
        let authStore = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude-extra-test"]),
            files: files,
            keychain: FakeKeychain(),
            now: { Self.now }
        )
        let client = ClaudeUsageClient(httpClient: http ?? StubClaudeHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
        })
        let scanner = ClaudeLogUsageScanner(
            environment: FakeEnvironment(),
            homeDirectory: { URL(fileURLWithPath: "/nonexistent") }
        )
        return ClaudeProvider(
            provider: provider,
            authStore: authStore,
            usageClient: client,
            logUsageScanner: scanner,
            now: { Self.now },
            pricing: { TestPricing.bundled }
        )
    }
}

private final class StubClaudeHTTPClient: HTTPClient, @unchecked Sendable {
    private let handler: @Sendable (HTTPRequest) throws -> HTTPResponse

    init(handler: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try handler(request)
    }
}
