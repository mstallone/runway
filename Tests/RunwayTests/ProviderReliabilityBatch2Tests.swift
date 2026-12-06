import XCTest
@testable import Runway

/// Regression tests for Copilot rate-limit status gating.
final class ProviderReliabilityBatch2Tests: XCTestCase {
    func testCopilotRateLimitedDoesNotFlagSuccessfulHTTP200WithZeroRemaining() {
        let okLastQuota = HTTPResponse(
            statusCode: 200,
            headers: ["x-ratelimit-remaining": "0"],
            body: Data("{}".utf8)
        )
        XCTAssertFalse(okLastQuota.isGitHubRateLimited)
        XCTAssertTrue(okLastQuota.hasGitHubRateLimitHeaders)

        let forbiddenRateLimit = HTTPResponse(
            statusCode: 403,
            headers: ["x-ratelimit-remaining": "0"],
            body: Data()
        )
        XCTAssertTrue(forbiddenRateLimit.isGitHubRateLimited)

        let tooMany = HTTPResponse(statusCode: 429, headers: [:], body: Data())
        XCTAssertTrue(tooMany.isGitHubRateLimited)
    }
}
