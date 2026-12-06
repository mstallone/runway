import XCTest
@testable import Runway

/// Regression tests for provider and pricing reliability fixes (Copilot rate-limit status gating,
/// Claude `.configDir` footprint usability checks).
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

    func testClaudeConfigDirFootprintRejectsCorruptCredentialsFile() {
        let configDir = "/tmp/claude-corrupt-\(UUID().uuidString)"
        let credPath = "\(configDir)/.credentials.json"
        let store = ClaudeAuthStore(
            files: FakeFiles([credPath: "not valid json"]),
            keychain: FakeKeychain(),
            scope: .configDir(path: configDir, keychainLiteral: configDir),
            allowsDesktopFallback: false
        )
        XCTAssertFalse(store.hasCredentialFootprint())
    }
}
