import XCTest
@testable import Runway

@MainActor
final class GrokRefreshErrorTests: XCTestCase {
    private nonisolated static let now = RunwayISO8601.date(from: "2026-06-18T12:00:00.000Z")!

    func testRefusedGrantOnExpiredTokenReportsExpiredSession() async {
        for status in [400, 401, 403] {
            let (provider, _) = makeExpiredProvider { request in
                if request.url == GrokUsageClient.refreshURL {
                    return HTTPResponse(statusCode: status, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
                }
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            let snapshot = await provider.refresh()
            XCTAssertEqual(errorText(snapshot), GrokAuthError.expired.localizedDescription, "HTTP \(status)")
            XCTAssertEqual(snapshot.loginRequired, true, "HTTP \(status)")
        }
    }

    func testRefreshOutageOnExpiredTokenReportsRequestFailureNotExpired() async {
        for status in [400, 429, 503] {
            let body = status == 400 ? #"{"error":"invalid_request"}"# : "Service Unavailable"
            let (provider, _) = makeExpiredProvider { request in
                if request.url == GrokUsageClient.refreshURL {
                    return HTTPResponse(statusCode: status, headers: [:], body: Data(body.utf8))
                }
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            let snapshot = await provider.refresh()
            XCTAssertEqual(errorText(snapshot), GrokUsageError.requestFailed(status).localizedDescription, "HTTP \(status)")
            XCTAssertNil(snapshot.loginRequired, "HTTP \(status)")
        }
    }

    func testRefreshTransportErrorOnExpiredTokenReportsConnectionFailed() async {
        let (provider, _) = makeExpiredProvider { request in
            if request.url == GrokUsageClient.refreshURL {
                throw URLError(.notConnectedToInternet)
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let snapshot = await provider.refresh()
        XCTAssertEqual(errorText(snapshot), GrokUsageError.connectionFailed.localizedDescription)
        XCTAssertNil(snapshot.loginRequired)
    }

    func testRefreshMalformedBodyOnExpiredTokenReportsInvalidResponse() async {
        let (provider, _) = makeExpiredProvider { request in
            if request.url == GrokUsageClient.refreshURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"token_type":"Bearer"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let snapshot = await provider.refresh()
        XCTAssertEqual(errorText(snapshot), GrokUsageError.invalidResponse.localizedDescription)
        XCTAssertNil(snapshot.loginRequired)
    }

    func testProbeOutageAfterSuccessfulRefreshDoesNotRerunProbe() async {
        let (provider, http) = makeExpiredProvider { request in
            if request.url == GrokUsageClient.refreshURL {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"access_token":"fresh-token","refresh_token":"fresh-refresh","expires_in":3600}"#.utf8)
                )
            }
            if request.url == GrokUsageClient.creditsConfigURL {
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }

        let snapshot = await provider.refresh()
        XCTAssertEqual(errorText(snapshot), GrokUsageError.requestFailed(503).localizedDescription)
        XCTAssertEqual(http.requests.filter { $0.url == GrokUsageClient.creditsConfigURL }.count, 1)
        XCTAssertEqual(http.requests.filter { $0.url == GrokUsageClient.refreshURL }.count, 1)
    }

    func testProbe401AfterSuccessfulRefreshRetriesOnceAndStops() async {
        let (provider, http) = makeExpiredProvider { request in
            if request.url == GrokUsageClient.refreshURL {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"access_token":"fresh-token","refresh_token":"fresh-refresh","expires_in":3600}"#.utf8)
                )
            }
            if request.url == GrokUsageClient.creditsConfigURL {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }

        let snapshot = await provider.refresh()
        XCTAssertEqual(errorText(snapshot), GrokAuthError.expired.localizedDescription)
        XCTAssertEqual(snapshot.loginRequired, true)
        XCTAssertEqual(http.requests.filter { $0.url == GrokUsageClient.creditsConfigURL }.count, 2)
        XCTAssertEqual(http.requests.filter { $0.url == GrokUsageClient.refreshURL }.count, 2)
    }

    func testRefreshOutageAfter401ReportsRequestFailureNotExpired() async {
        let files = FakeFiles([
            GrokAuthStore.authPath: #"{"https://auth.x.ai::client":{"key":"old-token","refresh_token":"refresh","expires_at":"2026-07-01T00:00:00.000Z"}}"#
        ])
        let httpClient = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.creditsConfigURL {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            if request.url == GrokUsageClient.refreshURL {
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = GrokProvider(
            authStore: GrokAuthStore(files: files, now: { Self.now }),
            usageClient: GrokUsageClient(httpClient: httpClient),
            logUsageScanner: noLogScanner(),
            now: { Self.now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()
        XCTAssertEqual(errorText(snapshot), GrokUsageError.requestFailed(503).localizedDescription)
        XCTAssertNil(snapshot.loginRequired)
    }

    func testProactiveRefreshOutageKeepsUsingStillValidToken() async {
        // Token expires in 2 minutes: within GrokAuthStore's proactive refresh margin, not yet expired.
        let soonExpiry = RunwayISO8601.string(from: Self.now.addingTimeInterval(120))
        let files = FakeFiles([
            GrokAuthStore.authPath: """
            {"https://auth.x.ai::client":{"key":"still-valid","refresh_token":"refresh","expires_at":"\(soonExpiry)"}}
            """
        ])
        let httpClient = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.refreshURL {
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            if request.url == GrokUsageClient.creditsConfigURL {
                XCTAssertEqual(request.headers["Authorization"], "Bearer still-valid")
                return HTTPResponse(statusCode: 200, headers: [:], body: GrokCreditsFixtures.capturedResponseBody)
            }
            if request.url == GrokUsageClient.settingsURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"subscription_tier_display":"SuperGrok"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = GrokProvider(
            authStore: GrokAuthStore(files: files, now: { Self.now }),
            usageClient: GrokUsageClient(httpClient: httpClient),
            logUsageScanner: noLogScanner(),
            now: { Self.now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()
        XCTAssertNil(errorText(snapshot))
        XCTAssertEqual(snapshot.plan, "SuperGrok")
        XCTAssertEqual(snapshot.loginRequired, false)
    }

    func testTransientFailurePreferredOverExpiredAcrossMultipleCandidates() async {
        let files = FakeFiles([
            GrokAuthStore.authPath: """
            {
              "https://auth.x.ai::a": {"key":"expired-a","refresh_token":"r-a","expires_at":"2026-01-01T00:00:00.000Z"},
              "https://auth.x.ai::b": {"key":"expired-b","refresh_token":"r-b","expires_at":"2026-01-01T00:00:00.000Z"}
            }
            """
        ])
        let httpClient = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.refreshURL {
                let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                if body.contains("r-a") {
                    return HTTPResponse(statusCode: 503, headers: [:], body: Data())
                }
                return HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = GrokProvider(
            authStore: GrokAuthStore(files: files, now: { Self.now }),
            usageClient: GrokUsageClient(httpClient: httpClient),
            logUsageScanner: noLogScanner(),
            now: { Self.now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()
        XCTAssertEqual(errorText(snapshot), GrokUsageError.requestFailed(503).localizedDescription)
        XCTAssertNil(snapshot.loginRequired)
    }

    private func errorText(_ snapshot: ProviderSnapshot) -> String? {
        guard case .badge(_, let text, _, _) = snapshot.lines.first(where: { $0.isError }) else { return nil }
        return text
    }

    private func makeExpiredProvider(
        handler: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse
    ) -> (GrokProvider, RoutingHTTPClient) {
        let files = FakeFiles([
            GrokAuthStore.authPath: #"{"https://auth.x.ai::client":{"key":"expired-token","refresh_token":"refresh","expires_at":"2026-01-01T00:00:00.000Z"}}"#
        ])
        let http = RoutingHTTPClient(handler: handler)
        let provider = GrokProvider(
            authStore: GrokAuthStore(files: files, now: { Self.now }),
            usageClient: GrokUsageClient(httpClient: http),
            logUsageScanner: noLogScanner(),
            now: { Self.now },
            pricing: { TestPricing.bundled }
        )
        return (provider, http)
    }

    private func noLogScanner() -> GrokLogUsageScanner {
        GrokLogUsageScanner(files: FakeFiles(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/home/none") })
    }
}
