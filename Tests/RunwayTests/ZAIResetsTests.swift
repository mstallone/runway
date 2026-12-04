import XCTest
@testable import Runway

@MainActor
final class ZAIResetsTests: XCTestCase {
    private nonisolated static let now = RunwayISO8601.date(from: "2026-06-18T12:00:00Z")!

    func testMapsAvailableUnexpiredSessionAndWeeklyResetsSortedEarliestFirst() throws {
        // 2026-06-18 20:00:00 UTC+8 == 2026-06-18 12:00:00 UTC (now)
        let body = Data(#"""
        {
          "success": true,
          "data": {
            "fiveHourResets": [
              {"recordId": 10, "available": true, "expireTime": "2026-06-25 18:00:00", "grantType": "PROMO"},
              {"recordId": 11, "available": false, "expireTime": "2026-06-20 10:00:00", "grantType": "PROMO"},
              {"recordId": 12, "available": true, "expireTime": "2026-06-18 20:00:00", "grantType": "PROMO"}
            ],
            "weekResets": [
              {"recordId": 20, "available": true, "expireTime": "2026-06-22 08:30:00", "grantType": "PLAN"}
            ]
          }
        }
        """#.utf8)

        let line = try ZAIResetsMapper.line(from: body, now: Self.now)
        guard case .values(let label, let values, _, let expiries, _, _) = line else {
            return XCTFail("expected .values line")
        }
        XCTAssertEqual(label, ZAIResetsMapper.lineLabel)
        XCTAssertEqual(values, [MetricValue(number: 2, kind: .count, label: "available")])
        XCTAssertEqual(expiries, [
            RunwayISO8601.date(from: "2026-06-22T00:30:00Z")!,
            RunwayISO8601.date(from: "2026-06-25T10:00:00Z")!
        ])
    }

    func testEmptyAvailableResetsProducesZeroAvailableLine() throws {
        let body = Data(#"{"success":true,"data":{"fiveHourResets":[],"weekResets":[]}}"#.utf8)
        let line = try ZAIResetsMapper.line(from: body, now: Self.now)
        guard case .values(_, let values, _, let expiries, _, _) = line else {
            return XCTFail("expected .values line")
        }
        XCTAssertEqual(values, [MetricValue(number: 0, kind: .count, label: "available")])
        XCTAssertTrue(expiries.isEmpty)
    }

    func testToleratesNullAndAbsentWindowLists() throws {
        let withNull = Data(#"{"success":true,"data":{"fiveHourResets":[{"available":true,"expireTime":"2026-06-25 18:00:00"}],"weekResets":null}}"#.utf8)
        let nullLine = try ZAIResetsMapper.line(from: withNull, now: Self.now)
        guard case .values(_, let nullValues, _, let nullExpiries, _, _) = nullLine else {
            return XCTFail("expected .values line")
        }
        XCTAssertEqual(nullValues.first?.number, 1)
        XCTAssertEqual(nullExpiries, [RunwayISO8601.date(from: "2026-06-25T10:00:00Z")!])

        let withAbsent = Data(#"{"success":true,"data":{"fiveHourResets":[]}}"#.utf8)
        let absentLine = try ZAIResetsMapper.line(from: withAbsent, now: Self.now)
        guard case .values(_, let absentValues, _, let absentExpiries, _, _) = absentLine else {
            return XCTFail("expected .values line")
        }
        XCTAssertEqual(absentValues.first?.number, 0)
        XCTAssertTrue(absentExpiries.isEmpty)
    }

    func testRejectsMalformedResetsPayloads() {
        let malformed = [
            #"{"success":false,"data":{"fiveHourResets":[]}}"#,
            #"{"success":true,"data":{}}"#,
            #"{"success":true,"data":{"fiveHourResets":"bad"}}"#,
            #"{"success":true,"data":{"fiveHourResets":[{"expireTime":"2026-06-25 18:00:00"}]}}"#,
            #"{"success":true,"data":{"fiveHourResets":[{"available":"yes","expireTime":"2026-06-25 18:00:00"}]}}"#,
            #"{"success":true,"data":{"fiveHourResets":[{"available":true,"expireTime":"2026-02-30 12:00:00"}]}}"#
        ]
        for json in malformed {
            XCTAssertThrowsError(try ZAIResetsMapper.line(from: Data(json.utf8), now: Self.now), json)
        }
    }

    func testRefreshIncludesRateLimitResetsWhenAvailable() async {
        let http = RoutingHTTPClient { request in
            switch request.url {
            case ZAIUsageClient.quotaURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Self.quotaBody)
            case ZAIUsageClient.subscriptionURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"success":true,"data":[{"productName":"GLM Max"}]}"#.utf8))
            case ZAIUsageClient.resetListURL:
                XCTAssertEqual(request.headers["Authorization"], "Bearer zai-key")
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"success":true,"data":{"fiveHourResets":[{"recordId":1,"available":true,"expireTime":"2026-06-25 18:00:00","grantType":"PROMO"}]}}"#.utf8)
                )
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let provider = makeProvider(http: http)

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorText)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        guard case .values(_, let values, _, let expiries, _, _) = snapshot.line(label: ZAIResetsMapper.lineLabel) else {
            return XCTFail("expected Rate Limit Resets line")
        }
        XCTAssertEqual(values.first?.number, 1)
        XCTAssertEqual(expiries, [RunwayISO8601.date(from: "2026-06-25T10:00:00Z")!])
    }

    func testResetsFetchFailureOmitsRowWithoutFailingMeters() async {
        let http = RoutingHTTPClient { request in
            switch request.url {
            case ZAIUsageClient.quotaURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Self.quotaBody)
            case ZAIUsageClient.resetListURL:
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let provider = makeProvider(http: http)

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorText)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertNil(snapshot.line(label: ZAIResetsMapper.lineLabel))
    }

    func testNoCodingPlanSkipsResetsFetch() async {
        let http = RoutingHTTPClient { request in
            switch request.url {
            case ZAIUsageClient.quotaURL:
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"success":false,"code":500,"msg":"no active coding plan"}"#.utf8)
                )
            default:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"success":true,"data":[]}"#.utf8))
            }
        }
        let provider = makeProvider(http: http)

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorText, ZAIUsageError.noCodingPlan.localizedDescription)
        XCTAssertFalse(http.requests.contains { $0.url == ZAIUsageClient.resetListURL })
    }

    func testResetsTransportAndMalformedBodyFailuresOmitRowWithoutFailingMeters() async {
        let transportHTTP = RoutingHTTPClient { request in
            switch request.url {
            case ZAIUsageClient.quotaURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Self.quotaBody)
            case ZAIUsageClient.resetListURL:
                throw URLError(.timedOut)
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let transportSnapshot = await makeProvider(http: transportHTTP).refresh()
        XCTAssertNil(transportSnapshot.errorText)
        XCTAssertNotNil(transportSnapshot.line(label: "Session"))
        XCTAssertNil(transportSnapshot.line(label: ZAIResetsMapper.lineLabel))

        let malformedHTTP = RoutingHTTPClient { request in
            switch request.url {
            case ZAIUsageClient.quotaURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Self.quotaBody)
            case ZAIUsageClient.resetListURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"success":true,"data":{}}"#.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let malformedSnapshot = await makeProvider(http: malformedHTTP).refresh()
        XCTAssertNil(malformedSnapshot.errorText)
        XCTAssertNotNil(malformedSnapshot.line(label: "Session"))
        XCTAssertNil(malformedSnapshot.line(label: ZAIResetsMapper.lineLabel))
    }

    func testDefaultLayoutPlacesZAIResetsOnDemandUnpinnedAndLast() {
        XCTAssertTrue(DefaultLayout.metricIDs.contains("zai.rateLimitResets"))
        XCTAssertTrue(DefaultLayout.expandedMetricIDs.contains("zai.rateLimitResets"))
        XCTAssertFalse(DefaultLayout.pinnedMetricIDs.contains("zai.rateLimitResets"))
        XCTAssertEqual(
            ZAIProvider().widgetDescriptors.map(\.id),
            ["zai.session", "zai.weekly", "zai.webSearches", "zai.rateLimitResets"]
        )
    }

    private func makeProvider(http: RoutingHTTPClient) -> ZAIProvider {
        ZAIProvider(
            authStore: ZAIAuthStore(files: FakeFiles(), environment: FakeEnvironment(["ZAI_API_KEY": "zai-key"])),
            usageClient: ZAIUsageClient(http: http),
            now: { Self.now }
        )
    }

    private nonisolated static let quotaBody = Data(#"""
    {
      "code": 200,
      "success": true,
      "data": {
        "limits": [
          {"type": "CREDIT_LIMIT", "unit": 3, "number": 5, "percentage": 25, "nextResetTime": 1781800000000}
        ]
      }
    }
    """#.utf8)
}
