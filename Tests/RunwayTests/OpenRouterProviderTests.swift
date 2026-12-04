import XCTest
@testable import Runway

final class OpenRouterAuthStoreTests: XCTestCase {
    func testPrefersConfigFileOverEnvironment() {
        // Config file wins so editing it to rotate the key isn't shadowed by a stale env value.
        let store = OpenRouterAuthStore(
            files: FakeFiles([OpenRouterAuthStore.configPaths[0]: #"{"apiKey":"sk-or-file"}"#]),
            environment: FakeEnvironment(["OPENROUTER_API_KEY": "sk-or-env"])
        )

        let auth = store.loadAPIKey()

        XCTAssertEqual(auth?.apiKey, "sk-or-file")
    }

    func testReadsAlternateConfigPath() {
        let store = OpenRouterAuthStore(
            files: FakeFiles(["~/.config/openrouter/key.json": "sk-or-alt"]),
            environment: FakeEnvironment()
        )

        XCTAssertEqual(store.loadAPIKey()?.apiKey, "sk-or-alt")
    }

    func testShortEnvNameIsOnlyTheFallback() {
        func key(_ env: [String: String]) -> String? {
            OpenRouterAuthStore(files: FakeFiles(), environment: FakeEnvironment(env)).loadAPIKey()?.apiKey
        }
        XCTAssertEqual(key(["OPENROUTER_KEY": "sk-or-short"]), "sk-or-short")
        XCTAssertEqual(key(["OPENROUTER_API_KEY": "sk-or-main", "OPENROUTER_KEY": "sk-or-short"]), "sk-or-main")
    }

    func testSaveAPIKeyRejectsEmptyKey() {
        let files = FakeFiles()
        let store = OpenRouterAuthStore(files: files, environment: FakeEnvironment())

        XCTAssertThrowsError(try store.saveAPIKey("   ")) { error in
            XCTAssertEqual(error as? OpenRouterAuthError, .missingKey)
        }
        XCTAssertNil(files.files[OpenRouterAuthStore.configPaths[0]])
    }
}

final class OpenRouterUsageMapperTests: XCTestCase {
    func testCreditsLinesGiveBalanceOnly() throws {
        let lines = OpenRouterUsageMapper.creditsLines(from: ["total_credits": 277.47, "total_usage": 178.20])

        XCTAssertNil(progress(lines, "Credits"))
        XCTAssertEqual(try XCTUnwrap(dollars(lines, "Balance")), 99.27, accuracy: 0.001)
    }

    func testCreditsLinesEmptyWithoutUsableTotal() {
        XCTAssertTrue(OpenRouterUsageMapper.creditsLines(from: ["foo": "bar"]).isEmpty)
    }

    func testZeroCreditsStillReportsZeroBalance() {
        let lines = OpenRouterUsageMapper.creditsLines(from: ["total_credits": 0, "total_usage": 0])

        // Balance is still shown as a real, measured zero — not "No data".
        XCTAssertEqual(dollars(lines, "Balance"), 0)
    }

    func testKeyMetricsGivePlanPeriodSpendAndCap() throws {
        let mapped = OpenRouterUsageMapper.keyMetrics(from: [
            "is_free_tier": false,
            "usage_daily": 0,
            "usage_weekly": 1.25,
            "usage_monthly": 4.5,
            "usage": 2,
            "limit": 5,
            "limit_remaining": 3
        ])

        XCTAssertEqual(mapped.plan, "Pay as you go")
        // A real, measured zero is shown — not collapsed to "No data".
        XCTAssertEqual(dollars(mapped.lines, "Today"), 0)
        XCTAssertEqual(dollars(mapped.lines, "This Week"), 1.25)
        XCTAssertEqual(dollars(mapped.lines, "This Month"), 4.5)
        let keyLimit = try XCTUnwrap(progress(mapped.lines, "Key Limit"))
        XCTAssertEqual(keyLimit.used, 2)
        XCTAssertEqual(keyLimit.limit, 5)
    }

    func testKeyLimitUsesCurrentWindowNotLifetimeUsage() throws {
        // After a daily/weekly/monthly reset, lifetime `usage` still includes prior windows.
        // `limit_remaining` is the current window, so used is limit - remaining — not lifetime.
        let mapped = OpenRouterUsageMapper.keyMetrics(from: [
            "usage": 12,
            "limit": 5,
            "limit_remaining": 3
        ])

        let keyLimit = try XCTUnwrap(progress(mapped.lines, "Key Limit"))
        XCTAssertEqual(keyLimit.used, 2)
        XCTAssertEqual(keyLimit.limit, 5)
    }

    func testKeyMetricsOmitCapWhenUnset() {
        let mapped = OpenRouterUsageMapper.keyMetrics(from: ["is_free_tier": true, "limit": NSNull()])

        XCTAssertEqual(mapped.plan, "Free tier")
        XCTAssertNil(progress(mapped.lines, "Key Limit"))
    }

    func testKeyLimitDerivesUTCResetWindows() throws {
        // Wednesday 2026-06-17 15:30:00 UTC
        let now = RunwayISO8601.date(from: "2026-06-17T15:30:00Z")!

        let daily = OpenRouterUsageMapper.keyMetrics(
            from: ["limit": 10, "limit_remaining": 4, "limit_reset": "daily"],
            now: now
        )
        let dailyLine = try XCTUnwrap(progressDetails(daily.lines, "Key Limit"))
        XCTAssertEqual(dailyLine.resetsAt, RunwayISO8601.date(from: "2026-06-18T00:00:00Z"))
        XCTAssertEqual(dailyLine.periodDurationMs, MetricPeriod.dayMs)

        let weekly = OpenRouterUsageMapper.keyMetrics(
            from: ["limit": 10, "limit_remaining": 4, "limit_reset": "weekly"],
            now: now
        )
        let weeklyLine = try XCTUnwrap(progressDetails(weekly.lines, "Key Limit"))
        // ISO-8601 week starting Monday 2026-06-15 ends Monday 2026-06-22 00:00:00 UTC.
        XCTAssertEqual(weeklyLine.resetsAt, RunwayISO8601.date(from: "2026-06-22T00:00:00Z"))
        XCTAssertEqual(weeklyLine.periodDurationMs, MetricPeriod.weekMs)

        let monthly = OpenRouterUsageMapper.keyMetrics(
            from: ["limit": 10, "limit_remaining": 4, "limit_reset": "monthly"],
            now: now
        )
        let monthlyLine = try XCTUnwrap(progressDetails(monthly.lines, "Key Limit"))
        XCTAssertEqual(monthlyLine.resetsAt, RunwayISO8601.date(from: "2026-07-01T00:00:00Z"))
        XCTAssertEqual(monthlyLine.periodDurationMs, 30 * MetricPeriod.dayMs)

        let lifetime = OpenRouterUsageMapper.keyMetrics(
            from: ["limit": 10, "limit_remaining": 4],
            now: now
        )
        let lifetimeLine = try XCTUnwrap(progressDetails(lifetime.lines, "Key Limit"))
        XCTAssertNil(lifetimeLine.resetsAt)
        XCTAssertNil(lifetimeLine.periodDurationMs)
    }

    func testManagementKeyReturnsEmptyKeyLines() {
        let mapped = OpenRouterUsageMapper.keyMetrics(from: [
            "is_free_tier": false,
            "is_management_key": true,
            "usage_daily": 0,
            "usage_weekly": 0,
            "usage_monthly": 0
        ])
        XCTAssertEqual(mapped.plan, "Pay as you go")
        XCTAssertTrue(mapped.isManagementKey)
        XCTAssertTrue(mapped.lines.isEmpty)
    }

    func testKeysPageSpendFailsClosedOnMissingFieldOrNonArrayData() {
        let missingWeekly = Data(#"{"data":[{"usage_daily":1.0,"usage_monthly":3.0}]}"#.utf8)
        XCTAssertThrowsError(try OpenRouterUsageMapper.keysPageSpend(from: missingWeekly)) { error in
            XCTAssertEqual(error as? OpenRouterUsageError, .invalidResponse)
        }

        let nonArrayData = Data(#"{"data":{"usage_daily":1.0,"usage_weekly":2.0,"usage_monthly":3.0}}"#.utf8)
        XCTAssertThrowsError(try OpenRouterUsageMapper.keysPageSpend(from: nonArrayData)) { error in
            XCTAssertEqual(error as? OpenRouterUsageError, .invalidResponse)
        }
    }

    private func progress(_ lines: [MetricLine], _ label: String) -> (used: Double, limit: Double)? {
        progressDetails(lines, label).map { ($0.used, $0.limit) }
    }

    private func progressDetails(
        _ lines: [MetricLine],
        _ label: String
    ) -> (used: Double, limit: Double, resetsAt: Date?, periodDurationMs: Int?)? {
        guard case .progress(_, let used, let limit, _, let resetsAt, let periodDurationMs, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return (used, limit, resetsAt, periodDurationMs)
    }

    private func dollars(_ lines: [MetricLine], _ label: String) -> Double? {
        guard case .values(_, let values, _, _, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return values.first(where: { $0.kind == .dollars })?.number
    }
}

@MainActor
final class OpenRouterProviderTests: XCTestCase {
    func testRefreshMapsBothEndpoints() async throws {
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-test"),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { request in
                if request.url.absoluteString == OpenRouterUsageClient.creditsURL {
                    XCTAssertEqual(request.headers["Authorization"], "Bearer sk-or-test")
                    return jsonResponse(["data": ["total_credits": 100, "total_usage": 40]])
                }
                return jsonResponse(["data": ["is_free_tier": false, "usage_daily": 0.5]])
            }),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Pay as you go")
        XCTAssertNil(snapshot.line(label: "Credits"))
        XCTAssertNotNil(snapshot.line(label: "Balance"))
        XCTAssertNotNil(snapshot.line(label: "Today"))
    }

    func testRefreshSurvivesKeyEndpointFailure() async {
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-test"),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { request in
                if request.url.absoluteString == OpenRouterUsageClient.creditsURL {
                    return jsonResponse(["data": ["total_credits": 100, "total_usage": 40]])
                }
                throw OpenRouterUsageError.connectionFailed
            })
        )

        let snapshot = await provider.refresh()

        XCTAssertFalse(snapshot.lines.contains { $0.isError })
        XCTAssertNotNil(snapshot.line(label: "Balance"))
    }

    func testRefreshShowsKeyDataWhenCreditsForbidden() async {
        // If `/credits` is gated (403) but `/key` succeeds, still show the spend rows rather than erroring.
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-test"),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { request in
                if request.url.absoluteString == OpenRouterUsageClient.creditsURL {
                    return HTTPResponse(statusCode: 403, headers: [:], body: Data("{}".utf8))
                }
                return jsonResponse(["data": ["is_free_tier": false, "usage_daily": 0.5, "usage_weekly": 2]])
            })
        )

        let snapshot = await provider.refresh()

        XCTAssertFalse(snapshot.lines.contains { $0.isError })
        XCTAssertNotNil(snapshot.line(label: "Today"))
        XCTAssertNil(snapshot.line(label: "Balance"))
    }

    func testRefreshWithoutKeyReportsNotLoggedIn() async {
        let provider = OpenRouterProvider(
            authStore: OpenRouterAuthStore(files: FakeFiles(), environment: FakeEnvironment()),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { _ in
                XCTFail("should not hit the network without a key")
                return jsonResponse([:])
            })
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorText, OpenRouterAuthError.missingKey.localizedDescription)
    }

    func testRefreshOnAuthFailureReportsInvalidKey() async {
        // Both endpoints reject the key — nothing usable comes back, so it's a hard auth failure.
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-bad"),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { _ in
                HTTPResponse(statusCode: 401, headers: [:], body: Data("{}".utf8))
            })
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorText, OpenRouterAuthError.invalidKey.localizedDescription)
    }

    func testRefreshDoesNotReportInvalidKeyWhenOnlyCreditsForbidden() async {
        // `/credits` 403 (gated for this key type) but `/key` 200 — the key is valid, just gated for
        // credits. With no usable lines, the error must NOT be "invalid key" (it's not the key's fault).
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-test"),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { request in
                if request.url.absoluteString == OpenRouterUsageClient.creditsURL {
                    return HTTPResponse(statusCode: 403, headers: [:], body: Data("{}".utf8))
                }
                // `/key` returns 200 but with no usable fields → no metric lines.
                return jsonResponse(["data": [:]])
            })
        )

        let snapshot = await provider.refresh()

        guard case .badge(_, let text, _, _) = snapshot.lines.first else {
            return XCTFail("expected an error badge")
        }
        XCTAssertNotEqual(text, OpenRouterAuthError.invalidKey.localizedDescription)
    }

    func testProviderAPIKeyManagingDelegatesToAuthStore() throws {
        let files = FakeFiles()
        let provider = OpenRouterProvider(
            authStore: OpenRouterAuthStore(files: files, environment: FakeEnvironment(["OPENROUTER_API_KEY": "sk-or-env"])),
            usageClient: OpenRouterUsageClient(http: RoutingHTTPClient { _ in jsonResponse([:]) })
        )

        XCTAssertEqual(provider.apiKeyStatus, .fromEnvironment)
        XCTAssertEqual(provider.currentAPIKey(), "sk-or-env")

        try provider.saveAPIKey("sk-or-saved")
        XCTAssertEqual(provider.apiKeyStatus, .overrideActive)
        XCTAssertEqual(provider.currentAPIKey(), "sk-or-saved")

        try provider.deleteAPIKey()
        XCTAssertEqual(provider.apiKeyStatus, .fromEnvironment)
    }

    func testManagementKeySumsPaginatedKeysSpendRegardlessOfPageSize() async throws {
        // Short page (2 items) followed by another non-empty page (1 item) then an empty page:
        // advancing offset by returned count sums every page without assuming a 100-item page size.
        let page0 = [
            ["usage_daily": 1.0, "usage_weekly": 2.0, "usage_monthly": 5.0],
            ["usage_daily": 2.5, "usage_weekly": 4.0, "usage_monthly": 10.0]
        ]
        let page1 = [
            ["usage_daily": 1.5, "usage_weekly": 3.0, "usage_monthly": 7.0]
        ]
        let http = RoutingHTTPClient { request in
            switch request.url.absoluteString {
            case OpenRouterUsageClient.creditsURL:
                return jsonResponse(["data": ["total_credits": 100, "total_usage": 25]])
            case OpenRouterUsageClient.keyURL:
                return jsonResponse([
                    "data": [
                        "is_free_tier": false,
                        "is_management_key": true,
                        "usage_daily": 0,
                        "usage_weekly": 0,
                        "usage_monthly": 0
                    ]
                ])
            case "\(OpenRouterUsageClient.keysURL)?include_disabled=true&include_expired=true&offset=0":
                return jsonResponse(["data": page0])
            case "\(OpenRouterUsageClient.keysURL)?include_disabled=true&include_expired=true&offset=2":
                return jsonResponse(["data": page1])
            case "\(OpenRouterUsageClient.keysURL)?include_disabled=true&include_expired=true&offset=3":
                return jsonResponse(["data": []])
            default:
                XCTFail("unexpected request: \(request.url.absoluteString)")
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-mgmt"),
            usageClient: OpenRouterUsageClient(http: http)
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Pay as you go")
        XCTAssertEqual(try XCTUnwrap(dollarValue(snapshot, "Balance")), 75.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dollarValue(snapshot, "Today")), 5.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dollarValue(snapshot, "This Week")), 9.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dollarValue(snapshot, "This Month")), 22.0, accuracy: 0.001)
        XCTAssertNil(snapshot.line(label: "Key Limit"))
    }

    func testManagementKeyOmitsPeriodSpendWhenLaterPageFails() async throws {
        let page0 = [
            ["usage_daily": 1.0, "usage_weekly": 2.0, "usage_monthly": 3.0]
        ]
        let http = RoutingHTTPClient { request in
            switch request.url.absoluteString {
            case OpenRouterUsageClient.creditsURL:
                return jsonResponse(["data": ["total_credits": 100, "total_usage": 25]])
            case OpenRouterUsageClient.keyURL:
                return jsonResponse(["data": ["is_free_tier": false, "is_management_key": true]])
            case "\(OpenRouterUsageClient.keysURL)?include_disabled=true&include_expired=true&offset=0":
                return jsonResponse(["data": page0])
            default:
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
        }
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-mgmt"),
            usageClient: OpenRouterUsageClient(http: http)
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorText)
        XCTAssertEqual(try XCTUnwrap(dollarValue(snapshot, "Balance")), 75.0, accuracy: 0.001)
        XCTAssertNil(snapshot.line(label: "Today"))
        XCTAssertNil(snapshot.line(label: "This Week"))
        XCTAssertNil(snapshot.line(label: "This Month"))
    }

    func testManagementKeySurfacesKeysErrorWhenCreditsAlsoFails() async {
        let http = RoutingHTTPClient { request in
            switch request.url.absoluteString {
            case OpenRouterUsageClient.creditsURL:
                return HTTPResponse(statusCode: 403, headers: [:], body: Data("{}".utf8))
            case OpenRouterUsageClient.keyURL:
                return jsonResponse(["data": ["is_free_tier": false, "is_management_key": true]])
            default:
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
        }
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-mgmt"),
            usageClient: OpenRouterUsageClient(http: http)
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorText, OpenRouterUsageError.requestFailed(503).localizedDescription)
    }

    func testManagementKeyCapsPaginationAndOmitsSpendWhenUnbounded() async throws {
        let nonEmptyPage = [
            ["usage_daily": 0.1, "usage_weekly": 0.1, "usage_monthly": 0.1]
        ]
        let http = RoutingHTTPClient { request in
            switch request.url.absoluteString {
            case OpenRouterUsageClient.creditsURL:
                return jsonResponse(["data": ["total_credits": 50, "total_usage": 10]])
            case OpenRouterUsageClient.keyURL:
                return jsonResponse(["data": ["is_free_tier": false, "is_management_key": true]])
            default:
                return jsonResponse(["data": nonEmptyPage])
            }
        }
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-mgmt"),
            usageClient: OpenRouterUsageClient(http: http)
        )

        let snapshot = await provider.refresh()

        let keysCalls = http.requests.filter { $0.url.absoluteString.hasPrefix(OpenRouterUsageClient.keysURL) }
        XCTAssertEqual(keysCalls.count, OpenRouterUsageClient.maxKeysPages)
        XCTAssertEqual(try XCTUnwrap(dollarValue(snapshot, "Balance")), 40.0, accuracy: 0.001)
        XCTAssertNil(snapshot.line(label: "Today"))
    }

    func testStandardKeyNeverFetchesListedKeys() async {
        let http = RoutingHTTPClient { request in
            if request.url.absoluteString == OpenRouterUsageClient.creditsURL {
                return jsonResponse(["data": ["total_credits": 50, "total_usage": 10]])
            }
            return jsonResponse(["data": ["is_free_tier": false, "usage_daily": 1.25]])
        }
        let provider = OpenRouterProvider(
            authStore: makeAuthStore(key: "sk-or-std"),
            usageClient: OpenRouterUsageClient(http: http)
        )

        let snapshot = await provider.refresh()

        XCTAssertFalse(http.requests.contains { $0.url.absoluteString.hasPrefix(OpenRouterUsageClient.keysURL) })
        XCTAssertEqual(dollarValue(snapshot, "Today"), 1.25)
    }

    private func dollarValue(_ snapshot: ProviderSnapshot, _ label: String) -> Double? {
        guard case .values(_, let values, _, _, _, _) = snapshot.line(label: label) else { return nil }
        return values.first(where: { $0.kind == .dollars })?.number
    }

    private func makeAuthStore(key: String) -> OpenRouterAuthStore {
        OpenRouterAuthStore(files: FakeFiles(), environment: FakeEnvironment(["OPENROUTER_API_KEY": key]))
    }
}

private func jsonResponse(_ object: [String: Any]) -> HTTPResponse {
    let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return HTTPResponse(statusCode: 200, headers: [:], body: body)
}
