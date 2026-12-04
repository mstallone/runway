import Foundation
import XCTest
@testable import Runway

final class CursorUnifiedAccountTests: XCTestCase {
    func testUnifiedAccountMapsComplatCreditsSingleTotalAndAdditionalUsage() throws {
        let usage: [String: Any] = [
            "enabled": true,
            "billingCycleStart": 1_790_000_000_000.0,
            "billingCycleEnd": 1_790_604_800_000.0,
            "planUsage": [
                "limit": 2000,
                "totalPercentUsed": 42,
                "autoPercentUsed": 10,
                "apiPercentUsed": 20
            ]
        ]
        let unified = CursorUnifiedBilling(
            creditBalance: ["usdRemainingCents": 581_149],
            usageStatus: [
                "availability": "available",
                "monthlyUsage": [
                    "usedCents": 12_500,
                    "limitCents": 50_000,
                    "periodStart": "2026-11-01T00:00:00.000Z",
                    "resetsAt": "2026-12-01T00:00:00.000Z"
                ]
            ]
        )

        let mapped = try CursorUsageMapper.mapUsage(
            usage: usage,
            planName: "Ultra",
            creditGrants: nil,
            stripeBalanceCents: 0,
            unified: unified
        )

        XCTAssertEqual(mapped.plan, "Ultra")
        // Unified accounts collapse to Total usage only (no separate Cursor models / Other models).
        guard case .progress(_, let totalUsed, let totalLimit, let totalFormat, _, _, _)? =
            mapped.lines.first(where: { $0.label == "Total usage" }) else {
            return XCTFail("Missing Total usage progress line")
        }
        XCTAssertEqual(totalUsed, 42, accuracy: 0.0001)
        XCTAssertEqual(totalLimit, 100, accuracy: 0.0001)
        XCTAssertEqual(totalFormat, .percent)
        XCTAssertNil(mapped.lines.first { $0.label == "Cursor models" })
        XCTAssertNil(mapped.lines.first { $0.label == "Other models" })

        guard case .values(_, let credits, _, _, _, _)? = mapped.lines.first(where: { $0.label == "Credits" }) else {
            return XCTFail("Missing Credits line")
        }
        XCTAssertEqual(try XCTUnwrap(credits.first?.number), 5811.49, accuracy: 0.0001)

        guard case .progress(_, let used, let limit, let format, _, _, _)? =
            mapped.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Missing On-demand progress line")
        }
        XCTAssertEqual(used, 125, accuracy: 0.0001)
        XCTAssertEqual(limit, 500, accuracy: 0.0001)
        XCTAssertEqual(format, .dollars)
    }

    func testUnifiedAccountOmitsAdditionalUsageWhenDisabledZeroLimitOrUncappedZeroSpend() throws {
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["limit": 2000, "totalPercentUsed": 10]
        ]
        for monthly: [String: Any] in [
            ["additionalUsageOff": true, "usedCents": 100, "limitCents": 5000],
            ["usedCents": 0, "limitCents": 0],
            ["usedCents": 0]
        ] {
            let mapped = try CursorUsageMapper.mapUsage(
                usage: usage,
                planName: "Pro",
                creditGrants: nil,
                stripeBalanceCents: 0,
                unified: CursorUnifiedBilling(
                    creditBalance: [:],
                    usageStatus: ["availability": "available", "monthlyUsage": monthly]
                )
            )
            XCTAssertNil(mapped.lines.first { $0.label == "Credits" })
            XCTAssertNil(mapped.lines.first { $0.label == "On-demand" })
        }

        let zeroCredits = try CursorUsageMapper.mapUsage(
            usage: usage,
            planName: "Pro",
            creditGrants: nil,
            stripeBalanceCents: 0,
            unified: CursorUnifiedBilling(creditBalance: ["usdRemainingCents": 0], usageStatus: nil)
        )
        XCTAssertNil(zeroCredits.lines.first { $0.label == "Credits" })

        let uncappedPositive = try CursorUsageMapper.mapUsage(
            usage: usage,
            planName: "Pro",
            creditGrants: nil,
            stripeBalanceCents: 0,
            unified: CursorUnifiedBilling(
                creditBalance: [:],
                usageStatus: ["availability": "available", "monthlyUsage": ["usedCents": 2500]]
            )
        )
        guard case .values(_, let values, _, _, _, _)? =
            uncappedPositive.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Expected uncapped On-demand .values line when used > 0")
        }
        XCTAssertEqual(try XCTUnwrap(values.first?.number), 25, accuracy: 0.0001)
    }

    @MainActor
    func testProviderRoutesMergedAccountToUnifiedEndpointsAndSkipsLegacyCredits() async throws {
        let accessToken = makeUnifiedCursorJWT(sub: "google-oauth2|unified-user")
        let http = RoutingHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("GetCurrentPeriodUsage") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "enabled": true,
                  "planUsage": {
                    "limit": 2000,
                    "totalPercentUsed": 42,
                    "autoPercentUsed": 10,
                    "apiPercentUsed": 20
                  }
                }
                """.utf8))
            }
            if url.contains("GetPlanInfo") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":"Ultra"},"isMerged":true}"#.utf8))
            }
            if url.contains("GetComplatCreditBalance") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"usdRemainingCents":581149}"#.utf8))
            }
            if url.contains("/api/dashboard/v2/usage-status") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "availability": "available",
                  "monthlyUsage": { "usedCents": 12500, "limitCents": 50000 }
                }
                """.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = CursorProvider(
            authStore: CursorAuthStore(
                sqlite: UnifiedCursorSQLite(values: [CursorAuthStore.accessTokenKey: accessToken]),
                keychain: FakeKeychain()
            ),
            usageClient: CursorUsageClient(http: http),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Ultra")
        XCTAssertNil(snapshot.lines.first { $0.label == "Cursor models" })
        XCTAssertNil(snapshot.lines.first { $0.label == "Other models" })
        XCTAssertTrue(http.requests.contains { $0.url.absoluteString.contains("GetComplatCreditBalance") })
        XCTAssertTrue(http.requests.contains { $0.url.absoluteString.contains("/api/dashboard/v2/usage-status") })
        XCTAssertFalse(http.requests.contains { $0.url.absoluteString.contains("GetCreditGrantsBalance") })
        XCTAssertFalse(http.requests.contains { $0.url.absoluteString.contains("/api/auth/stripe") })

        guard case .values(_, let credits, _, _, _, _)? = snapshot.lines.first(where: { $0.label == "Credits" }) else {
            return XCTFail("Expected unified Credits line")
        }
        XCTAssertEqual(try XCTUnwrap(credits.first?.number), 5811.49, accuracy: 0.0001)
        guard case .progress(_, let used, let limit, _, _, _, _)? = snapshot.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Expected unified On-demand progress line")
        }
        XCTAssertEqual(used, 125, accuracy: 0.0001)
        XCTAssertEqual(limit, 500, accuracy: 0.0001)
    }

    @MainActor
    func testProviderStillRoutesMergedAccountWhenPlanInfoFieldIsInvalid() async throws {
        let accessToken = makeUnifiedCursorJWT(sub: "google-oauth2|unified-invalid-plan")
        let http = RoutingHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("GetCurrentPeriodUsage") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "enabled": true,
                  "planUsage": { "limit": 2000, "totalPercentUsed": 35, "autoPercentUsed": 10, "apiPercentUsed": 20 }
                }
                """.utf8))
            }
            if url.contains("GetPlanInfo") {
                // `planInfo` is missing/invalid, but `isMerged` is still true.
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"isMerged":true}"#.utf8))
            }
            if url.contains("GetComplatCreditBalance") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"usdRemainingCents":4000}"#.utf8))
            }
            if url.contains("/api/dashboard/v2/usage-status") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {
                  "availability": "available",
                  "monthlyUsage": { "usedCents": 500, "limitCents": 2000 }
                }
                """.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = CursorProvider(
            authStore: CursorAuthStore(
                sqlite: UnifiedCursorSQLite(values: [CursorAuthStore.accessTokenKey: accessToken]),
                keychain: FakeKeychain()
            ),
            usageClient: CursorUsageClient(http: http),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.plan)
        XCTAssertTrue(http.requests.contains { $0.url.absoluteString.contains("GetComplatCreditBalance") })
        XCTAssertTrue(http.requests.contains { $0.url.absoluteString.contains("/api/dashboard/v2/usage-status") })
        XCTAssertFalse(http.requests.contains { $0.url.absoluteString.contains("GetCreditGrantsBalance") })
        XCTAssertFalse(http.requests.contains { $0.url.absoluteString.contains("/api/auth/stripe") })
        XCTAssertNil(snapshot.lines.first { $0.label == "Cursor models" })
        XCTAssertNil(snapshot.lines.first { $0.label == "Other models" })
        guard case .values(_, let credits, _, _, _, _)? = snapshot.lines.first(where: { $0.label == "Credits" }) else {
            return XCTFail("Expected unified Credits line")
        }
        XCTAssertEqual(try XCTUnwrap(credits.first?.number), 40, accuracy: 0.0001)
    }
}

private func makeUnifiedCursorJWT(sub: String, exp: Double = 9_999_999_999) -> String {
    let payload = #"{"sub":"\#(sub)","exp":\#(exp)}"#
    let encoded = Data(payload.utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "")
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
    return "a.\(encoded).c"
}

private final class UnifiedCursorSQLite: SQLiteAccessing, @unchecked Sendable {
    private let values: [String: String]

    init(values: [String: String]) {
        self.values = values
    }

    func queryValue(path: String, sql: String) throws -> String? {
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

    func queryJSONRows(path: String, sql: String) throws -> String? { nil }
}
