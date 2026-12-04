import XCTest
@testable import Runway

final class CursorUsageMapperTests: XCTestCase {
    func testMapsCreditsUsageBreakdownAndOnDemand() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "billingCycleStart": 1_770_000_000_000,
                "billingCycleEnd": 1_772_592_000_000,
                "planUsage": [
                    "limit": 40_000,
                    "remaining": 32_000,
                    "totalPercentUsed": 20,
                    "autoPercentUsed": 12.5,
                    "apiPercentUsed": 7.5
                ],
                "spendLimitUsage": [
                    "individualLimit": 5_000,
                    "individualRemaining": 1_000
                ]
            ],
            planName: "pro plan",
            creditGrants: [
                "hasCreditGrants": true,
                "totalCents": "1000000",
                "usedCents": "264729"
            ],
            stripeBalanceCents: 991_544
        )

        XCTAssertEqual(mapped.plan, "Pro Plan")
        XCTAssertEqual(try XCTUnwrap(dollarValue(mapped.lines, "Credits")), 17268.15, accuracy: 0.001)
        XCTAssertEqual(progress(mapped.lines, "Total usage")?.used, 20)
        XCTAssertEqual(progress(mapped.lines, "Cursor models")?.used, 12.5)
        XCTAssertEqual(progress(mapped.lines, "Other models")?.used, 7.5)
        XCTAssertEqual(progress(mapped.lines, "On-demand")?.used, 40)
    }

    func testMapsGrokBotWeeklyUsageAndItsOwnResetWindow() throws {
        let line = try XCTUnwrap(CursorUsageMapper.mapGrokBotUsage([
            "usagePercent": 37.5,
            "currentPeriodStart": "2026-08-20T00:00:00Z",
            "nextResetTimestampUtc": "2026-08-27T00:00:00Z",
            "hasNonZeroIncludedLimit": true
        ]))

        let usage = try XCTUnwrap(progress([line], "Grok Bot usage"))
        XCTAssertEqual(usage.used, 37.5)
        XCTAssertEqual(usage.limit, 100)
        XCTAssertEqual(usage.resetsAt, RunwayISO8601.date(from: "2026-08-27T00:00:00Z"))
        XCTAssertEqual(usage.periodDurationMs, MetricPeriod.weekMs)
    }

    func testGrokBotUsageAllowsZeroAndClampsOverages() throws {
        let zero = try XCTUnwrap(CursorUsageMapper.mapGrokBotUsage(["usagePercent": 0]))
        let overage = try XCTUnwrap(CursorUsageMapper.mapGrokBotUsage(["usagePercent": 125]))

        XCTAssertEqual(progress([zero], "Grok Bot usage")?.used, 0)
        XCTAssertEqual(progress([zero], "Grok Bot usage")?.periodDurationMs, MetricPeriod.weekMs)
        XCTAssertEqual(progress([overage], "Grok Bot usage")?.used, 100)
    }

    func testGrokBotUsageRejectsPooledAndInvalidPersonalMeters() {
        XCTAssertNil(CursorUsageMapper.mapGrokBotUsage([
            "usagePercent": 42,
            "usesPooledEnterpriseAllowance": true
        ]))
        XCTAssertNil(CursorUsageMapper.mapGrokBotUsage([
            "usagePercent": 0,
            "hasNonZeroIncludedLimit": false
        ]))
        XCTAssertNil(CursorUsageMapper.mapGrokBotUsage([
            "usagePercent": 0,
            "includedLimitZero": true
        ]))
        XCTAssertNil(CursorUsageMapper.mapGrokBotUsage(["usagePercent": true]))
        XCTAssertNil(CursorUsageMapper.mapGrokBotUsage(["usagePercent": -1]))
        XCTAssertNil(CursorUsageMapper.mapGrokBotUsage(["hasNonZeroIncludedLimit": true]))
    }

    func testBoundedOnDemandDoesNotLetZeroSpendMaskPositiveUsage() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "billingCycleStart": 1_770_000_000_000,
                "billingCycleEnd": 1_772_592_000_000,
                "planUsage": [
                    "limit": 40_000,
                    "totalPercentUsed": 20
                ],
                "spendLimitUsage": [
                    "individualLimit": 5_000,
                    "individualRemaining": 4_500,
                    "individualUsed": 0,
                    "totalSpend": 1_200
                ]
            ],
            planName: "Ultra",
            creditGrants: nil,
            stripeBalanceCents: 0
        )

        XCTAssertEqual(progress(mapped.lines, "On-demand")?.used, 12)
    }

    func testMapsSpendOnlyOnDemandAsUnboundedUsage() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "billingCycleStart": 1_781_438_541_000,
                "billingCycleEnd": 1_784_030_541_000,
                "planUsage": [
                    "limit": 40_000,
                    "totalPercentUsed": 26.346,
                    "totalSpend": 52_692
                ],
                "spendLimitUsage": [
                    "individualUsed": 16_474,
                    "limitType": "user",
                    "totalSpend": 16_474
                ]
            ],
            planName: "Ultra",
            creditGrants: nil,
            stripeBalanceCents: 790_964
        )

        XCTAssertNil(progress(mapped.lines, "On-demand"))
        XCTAssertEqual(try XCTUnwrap(dollarValue(mapped.lines, "On-demand")), 164.74, accuracy: 0.001)
    }

    func testMapsRequestBasedFallback() throws {
        let mapped = try CursorUsageMapper.mapRequestBasedUsage(
            [
                "gpt-4": [
                    "numRequests": 39,
                    "maxRequestUsage": 500
                ],
                "startOfMonth": "2026-02-09T17:36:37.000Z"
            ],
            planName: "Team",
            unavailableMessage: "unavailable"
        )

        XCTAssertEqual(mapped.plan, "Team")
        XCTAssertEqual(progress(mapped.lines, "Requests")?.used, 39)
        XCTAssertEqual(progress(mapped.lines, "Requests")?.limit, 500)
        XCTAssertEqual(progress(mapped.lines, "Requests")?.periodDurationMs, CursorUsageMapper.billingPeriodMs)
    }

    func testTeamAccountEmitsDollarTotalUsageAndNoOrphanedBonusSpendLine() throws {
        // Team accounts report Total usage as a dollar meter and may carry a `bonusSpend` field. No
        // widget descriptor matches a "Bonus spend" label, so emitting one produced a line that could
        // never render. Regression: the mapper must not emit that orphaned line even when bonusSpend > 0.
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "billingCycleStart": 1_770_000_000_000,
                "billingCycleEnd": 1_772_592_000_000,
                "planUsage": [
                    "limit": 40_000,
                    "totalSpend": 10_000,
                    "bonusSpend": 2_500
                ]
            ],
            planName: "Team",
            creditGrants: nil,
            stripeBalanceCents: 0
        )

        XCTAssertEqual(mapped.plan, "Team")
        let total = try XCTUnwrap(progress(mapped.lines, "Total usage"))
        XCTAssertEqual(total.used, 100, accuracy: 0.001)    // $100.00 spent (totalSpend, cents → dollars)
        XCTAssertEqual(total.limit, 400, accuracy: 0.001)   // of a $400.00 limit
        XCTAssertFalse(mapped.lines.contains { $0.label == "Bonus spend" })
    }

    func testTeamBooleanTotalSpendFallsBackToLimitMinusRemaining() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": [
                    "limit": 40_000,
                    "remaining": 32_000,
                    "totalSpend": true
                ]
            ],
            planName: "Team",
            creditGrants: nil,
            stripeBalanceCents: 0
        )

        let total = try XCTUnwrap(progress(mapped.lines, "Total usage"))
        XCTAssertEqual(total.used, 80, accuracy: 0.001)
        XCTAssertEqual(total.limit, 400, accuracy: 0.001)
    }

    func testOrgRoutingKeepsUsableTotalPercentWithoutLimitOrPools() throws {
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["totalPercentUsed": 20]
        ]
        XCTAssertTrue(CursorPlanUsageFacts(usage: usage, planName: nil).planUsageUnusable)
        for membership in ["team", "enterprise"] {
            let route = CursorUsageMapper.routingPlanName(planInfoName: "Pro", membershipType: membership)
            XCTAssertFalse(CursorUsageMapper.shouldUseRequestBasedFallback(
                usage: usage, planName: route, planInfoUnavailable: false
            ).shouldFallback)
        }
        let mapped = try CursorUsageMapper.mapUsage(
            usage: usage, planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        guard case .progress(_, let used, let limit, let format, _, _, _) =
            mapped.lines.first(where: { $0.label == "Total usage" }) else {
            return XCTFail("Missing percent total for Team percent-only payload")
        }
        XCTAssertEqual(used, 20)
        XCTAssertEqual(limit, 100)
        XCTAssertEqual(format, .percent)
    }
}

@MainActor
final class CursorProviderTests: XCTestCase {
    func testGrokBotDescriptorLabelsAndLimitResource() {
        let grokBot = CursorProvider().widgetDescriptors.first { $0.id == "cursor.grokBot" }
        XCTAssertEqual(grokBot?.sample.title, "Grok Bot")
        XCTAssertEqual(grokBot?.metricLabel, "Grok Bot usage")
        XCTAssertEqual(grokBot?.limitResources.map(\.key), ["grokBot"])
    }

    func testRefreshFetchesLiveCursorUsage() async {
        let accessToken = makeCursorJWT(sub: "google-oauth2|user_abc123")
        let http = RoutingHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("GetCurrentPeriodUsage") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "enabled": true,
                  "billingCycleEnd": 1772592000000,
                  "planUsage": {
                    "limit": 40000,
                    "remaining": 32000,
                    "totalPercentUsed": 20,
                    "autoPercentUsed": 12.5,
                    "apiPercentUsed": 7.5
                  },
                  "spendLimitUsage": {
                    "individualLimit": 5000,
                    "individualRemaining": 1000
                  }
                }
                """.utf8))
            }
            if url.contains("GetPlanInfo") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":"pro plan"}}"#.utf8))
            }
            if url.contains("GetSandUsageStatus") {
                XCTAssertEqual(request.method, "POST")
                XCTAssertEqual(request.headers["Authorization"], "Bearer \(accessToken)")
                XCTAssertEqual(request.headers["Connect-Protocol-Version"], "1")
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "usagePercent": 37.5,
                  "currentPeriodStart": "2026-08-20T00:00:00Z",
                  "nextResetTimestampUtc": "2026-08-27T00:00:00Z",
                  "hasNonZeroIncludedLimit": true
                }
                """.utf8))
            }
            if url.contains("GetCreditGrantsBalance") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"hasCreditGrants":false}"#.utf8))
            }
            if url.contains("/api/auth/stripe") {
                XCTAssertEqual(request.headers["Cookie"], "WorkosCursorSessionToken=user_abc123%3A%3A\(accessToken)")
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"customerBalance":"-50000"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = CursorProvider(
            authStore: CursorAuthStore(
                sqlite: FakeSQLite(values: [CursorAuthStore.accessTokenKey: accessToken]),
                keychain: FakeKeychain()
            ),
            usageClient: CursorUsageClient(http: http),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Pro Plan")
        XCTAssertEqual(dollarValue(snapshot.lines, "Credits") ?? -1, 500)
        XCTAssertEqual(progress(snapshot.lines, "Total usage")?.used, 20)
        XCTAssertEqual(progress(snapshot.lines, "Grok Bot usage")?.used, 37.5)
        XCTAssertEqual(
            progress(snapshot.lines, "Grok Bot usage")?.resetsAt,
            RunwayISO8601.date(from: "2026-08-27T00:00:00Z")
        )
        XCTAssertEqual(progress(snapshot.lines, "Cursor models")?.used, 12.5)
        XCTAssertEqual(progress(snapshot.lines, "Other models")?.used, 7.5)
        XCTAssertEqual(progress(snapshot.lines, "On-demand")?.used, 40)
    }

    func testProTeamMembershipHandlesModelPoolsWithoutLimitAndPreservesPercentTotal() async throws {
        let accessToken = makeCursorJWT(sub: "google-oauth2|team-seat")
        let payloads: [([String: Any], Bool)] = [
            (["limit": 2000, "totalSpend": 400, "totalPercentUsed": 20], true),
            (["totalPercentUsed": 20], true),
            (["totalPercentUsed": 20, "autoPercentUsed": 10, "apiPercentUsed": 30], true),
            (["autoPercentUsed": 10, "apiPercentUsed": 30], false)
        ]
        for (planUsage, expectsTotal) in payloads {
            let body = try JSONSerialization.data(withJSONObject: ["enabled": true, "planUsage": planUsage])
            let http = RoutingHTTPClient { request in
                let url = request.url.absoluteString
                if url.contains("GetCurrentPeriodUsage") {
                    return HTTPResponse(statusCode: 200, headers: [:], body: body)
                }
                if url.contains("GetPlanInfo") {
                    return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":" Pro "}}"#.utf8))
                }
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            let provider = CursorProvider(
                authStore: CursorAuthStore(
                    sqlite: FakeSQLite(values: [
                        CursorAuthStore.accessTokenKey: accessToken,
                        CursorAuthStore.membershipTypeKey: "team"
                    ]),
                    keychain: FakeKeychain()
                ),
                usageClient: CursorUsageClient(http: http),
                now: { Date(timeIntervalSince1970: 1_800_000_000) }
            )

            let snapshot = await provider.refresh()

            XCTAssertNil(snapshot.errorText)
            XCTAssertEqual(snapshot.plan, "Team")
            if expectsTotal {
                guard case .progress(_, let used, let limit, let format, _, _, _) =
                    snapshot.lines.first(where: { $0.label == "Total usage" }) else {
                    return XCTFail("Missing percent total for Pro team seat")
                }
                XCTAssertEqual(used, 20)
                XCTAssertEqual(limit, 100)
                XCTAssertEqual(format, .percent)
            } else {
                XCTAssertEqual(progress(snapshot.lines, "Cursor models")?.used, 10)
                XCTAssertEqual(progress(snapshot.lines, "Other models")?.used, 30)
            }
        }
    }

    func testOrgSeatEnrichesMissingOnDemandAndSummaryMembershipWhilePersonalSeatSkipsSummary() async {
        let accessToken = makeCursorJWT(sub: "google-oauth2|org-seat")
        // 1. Team-shaped primary usage missing On-demand and local membership: calls usage-summary
        //    to fill Extra Usage and promote badge from Pro -> Enterprise. Empty credit-grants body
        //    without `hasCreditGrants` succeeds cleanly.
        let orgHTTP = RoutingHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("GetCurrentPeriodUsage") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "enabled": true,
                  "planUsage": { "autoPercentUsed": 15, "apiPercentUsed": 25, "totalPercentUsed": 20 },
                  "spendLimitUsage": { "limitType": "team" }
                }
                """.utf8))
            }
            if url.contains("GetPlanInfo") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":"Pro"}}"#.utf8))
            }
            if url.contains("GetCreditGrantsBalance") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{}"#.utf8))
            }
            if request.url == CursorUsageClient.usageSummaryURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "membershipType": "enterprise",
                  "individualUsage": {
                    "onDemand": { "enabled": true, "used": 2500, "limit": 10000 }
                  }
                }
                """.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let orgProvider = CursorProvider(
            authStore: CursorAuthStore(
                sqlite: FakeSQLite(values: [
                    CursorAuthStore.accessTokenKey: accessToken,
                    CursorAuthStore.membershipTypeKey: "pro"
                ]),
                keychain: FakeKeychain()
            ),
            usageClient: CursorUsageClient(http: orgHTTP),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let orgSnapshot = await orgProvider.refresh()
        XCTAssertEqual(orgSnapshot.plan, "Enterprise")
        XCTAssertEqual(progress(orgSnapshot.lines, "On-demand")?.used, 25)
        XCTAssertEqual(progress(orgSnapshot.lines, "On-demand")?.limit, 100)
        XCTAssertTrue(orgHTTP.requests.contains { $0.url == CursorUsageClient.usageSummaryURL })

        // 2. Personal Pro seat missing On-demand: must NOT call usage-summary.
        let personalHTTP = RoutingHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("GetCurrentPeriodUsage") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "enabled": true,
                  "planUsage": { "limit": 2000, "totalSpend": 400, "totalPercentUsed": 20 }
                }
                """.utf8))
            }
            if url.contains("GetPlanInfo") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":"Pro"}}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let personalProvider = CursorProvider(
            authStore: CursorAuthStore(
                sqlite: FakeSQLite(values: [
                    CursorAuthStore.accessTokenKey: accessToken,
                    CursorAuthStore.membershipTypeKey: "pro"
                ]),
                keychain: FakeKeychain()
            ),
            usageClient: CursorUsageClient(http: personalHTTP),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let personalSnapshot = await personalProvider.refresh()
        XCTAssertEqual(personalSnapshot.plan, "Pro")
        XCTAssertFalse(personalHTTP.requests.contains { $0.url == CursorUsageClient.usageSummaryURL })

        // 3. Enterprise seat from GetPlanInfo with no local membership and percent-only primary
        //    payload (no limit, no pools, no team spendLimitUsage): still enriches On-demand from
        //    usage-summary.
        let enterprisePercentOnlyHTTP = RoutingHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("GetCurrentPeriodUsage") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "enabled": true,
                  "planUsage": { "totalPercentUsed": 25 }
                }
                """.utf8))
            }
            if url.contains("GetPlanInfo") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":"Enterprise"}}"#.utf8))
            }
            if request.url == CursorUsageClient.usageSummaryURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "membershipType": "enterprise",
                  "individualUsage": {
                    "onDemand": { "enabled": true, "used": 1500, "limit": 5000 }
                  }
                }
                """.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let enterprisePercentOnlyProvider = CursorProvider(
            authStore: CursorAuthStore(
                sqlite: FakeSQLite(values: [CursorAuthStore.accessTokenKey: accessToken]),
                keychain: FakeKeychain()
            ),
            usageClient: CursorUsageClient(http: enterprisePercentOnlyHTTP),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let enterpriseSnapshot = await enterprisePercentOnlyProvider.refresh()
        XCTAssertEqual(enterpriseSnapshot.plan, "Enterprise")
        XCTAssertEqual(progress(enterpriseSnapshot.lines, "Total usage")?.used, 25)
        XCTAssertEqual(progress(enterpriseSnapshot.lines, "On-demand")?.used, 15)
        XCTAssertEqual(progress(enterpriseSnapshot.lines, "On-demand")?.limit, 50)
        XCTAssertTrue(enterprisePercentOnlyHTTP.requests.contains { $0.url == CursorUsageClient.usageSummaryURL })
    }

    func testAuthStoreCarriesMembershipForSQLiteAndSameSubjectKeychainButNotDifferentSubject() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredSameSub = makeCursorJWT(sub: "google-oauth2|same", exp: 1_700_000_000)
        let validSameSub = makeCursorJWT(sub: "google-oauth2|same", exp: 1_900_000_000)
        let validOtherSub = makeCursorJWT(sub: "google-oauth2|other", exp: 1_900_000_000)

        // SQLite active login carries normalized membershipType.
        let sqliteStore = CursorAuthStore(
            sqlite: FakeSQLite(values: [
                CursorAuthStore.accessTokenKey: validSameSub,
                CursorAuthStore.membershipTypeKey: "Enterprise"
            ]),
            keychain: FakeKeychain(),
            now: { now }
        )
        XCTAssertEqual(sqliteStore.loadCredentials(allowKeychainInteraction: true).state?.membershipType, "enterprise")

        // Expired SQLite + live same-subject keychain carries SQLite membershipType.
        let sameSubjectStore = CursorAuthStore(
            sqlite: FakeSQLite(values: [
                CursorAuthStore.accessTokenKey: expiredSameSub,
                CursorAuthStore.membershipTypeKey: "Enterprise"
            ]),
            keychain: FakeKeychain(validSameSub),
            now: { now }
        )
        let sameState = sameSubjectStore.loadCredentials(allowKeychainInteraction: true).state
        XCTAssertEqual(sameState?.source, .keychain)
        XCTAssertEqual(sameState?.membershipType, "enterprise")

        // Free SQLite + live DIFFERENT-subject keychain must leave membershipType nil.
        let differentSubjectStore = CursorAuthStore(
            sqlite: FakeSQLite(values: [
                CursorAuthStore.accessTokenKey: validSameSub,
                CursorAuthStore.membershipTypeKey: "free"
            ]),
            keychain: FakeKeychain(validOtherSub),
            now: { now }
        )
        let diffState = differentSubjectStore.loadCredentials(allowKeychainInteraction: true).state
        XCTAssertEqual(diffState?.source, .keychain)
        XCTAssertEqual(diffState?.accessToken, validOtherSub)
        XCTAssertNil(diffState?.membershipType)
    }
}

private func progress(_ lines: [MetricLine], _ label: String) -> (used: Double, limit: Double, resetsAt: Date?, periodDurationMs: Int?)? {
    guard case .progress(_, let used, let limit, _, let resetsAt, let periodDurationMs, _) = lines.first(where: { $0.label == label }) else {
        return nil
    }
    return (used, limit, resetsAt, periodDurationMs)
}

private func dollarValue(_ lines: [MetricLine], _ label: String) -> Double? {
    guard case .values(_, let values, _, _, _, _) = lines.first(where: { $0.label == label }) else {
        return nil
    }
    return values.first { $0.kind == .dollars }?.number
}

private func makeCursorJWT(sub: String = "google-oauth2|user", exp: Double = 9_999_999_999) -> String {
    let payload = #"{"sub":"\#(sub)","exp":\#(exp)}"#
    let encoded = Data(payload.utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "")
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
    return "a.\(encoded).c"
}

private final class FakeSQLite: SQLiteAccessing, @unchecked Sendable {
    var values: [String: String]

    init(values: [String: String] = [:]) {
        self.values = values
    }

    func queryValue(path: String, sql: String) throws -> String? {
        // The batched read folds matching keys into one JSON object, like sqlite's
        // `json_group_object` does.
        if sql.contains("json_group_object") {
            var object: [String: String] = [:]
            for (key, value) in values where sql.contains("'\(key)'") { object[key] = value }
            guard !object.isEmpty else { return nil }
            let data = try JSONSerialization.data(withJSONObject: object)
            return String(decoding: data, as: UTF8.self)
        }
        for (key, value) in values where sql.contains(key) {
            return value
        }
        return nil
    }

    // JSON row queries are not exercised here.
    func queryJSONRows(path: String, sql: String) throws -> String? { nil }
}

// RoutingHTTPClient lives in TestSupport.swift (shared, records requests).
