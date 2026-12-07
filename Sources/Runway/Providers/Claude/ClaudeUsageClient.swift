import Foundation

enum ClaudeUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return ProviderUsageErrorText.connectionFailed
        case .invalidResponse:
            return ProviderUsageErrorText.invalidResponse
        case .requestFailed(let statusCode):
            return ProviderUsageErrorText.requestFailed(statusCode: statusCode)
        }
    }
}

/// Read-only client for Claude's usage endpoint. Token rotation lives elsewhere and under strict
/// guards (`ClaudeTokenRenewal`): a second process refreshing a still-valid token can trip the
/// server's reuse detection, so only an already-expired token is ever renewed, and the rotated
/// credential is always written back to Claude Code's own store.
struct ClaudeUsageClient: Sendable {
    var httpClient: HTTPClient
    var cliVersion: @Sendable () async -> String

    init(
        httpClient: HTTPClient = URLSessionHTTPClient(),
        cliVersion: @escaping @Sendable () async -> String = { await ClaudeCLIVersionDetector.shared.resolveVersion() }
    ) {
        self.httpClient = httpClient
        self.cliVersion = cliVersion
    }

    /// `GET /api/oauth/usage`, the plain usage read Claude Code makes for its own usage display.
    func fetchUsage(accessToken: String, usageURL: URL) async throws -> HTTPResponse {
        try await sendUsageRequest(url: usageURL, accessToken: accessToken)
    }

    /// `GET /api/oauth/usage?cedar_ember=1&skip_spend=1`, the exact request Claude Code makes when
    /// checking for usage-limit reset grants (`cedar_ember`). Anthropic rate-limits this variant
    /// aggressively when polled on every refresh, so `ClaudeProvider` asks at most once an hour.
    /// The User-Agent follows Claude Code's own `claude-cli/<version> (external, cli)` format
    /// because Anthropic gates grant eligibility by client surface.
    func fetchResetGrants(accessToken: String, usageURL: URL) async throws -> HTTPResponse {
        try await sendUsageRequest(url: Self.resetGrantsURL(usageURL), accessToken: accessToken)
    }

    static func resetGrantsURL(_ usageURL: URL) -> URL {
        guard var components = URLComponents(url: usageURL, resolvingAgainstBaseURL: false) else { return usageURL }
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "cedar_ember", value: "1"),
            URLQueryItem(name: "skip_spend", value: "1")
        ]
        return components.url ?? usageURL
    }

    private func sendUsageRequest(url: URL, accessToken: String) async throws -> HTTPResponse {
        let version = await cliVersion()
        return try await httpClient.send(
            HTTPRequest(
                method: "GET",
                url: url,
                headers: [
                    "Authorization": "Bearer \(accessToken.trimmingCharacters(in: .whitespacesAndNewlines))",
                    "Accept": "application/json",
                    "Content-Type": "application/json",
                    "anthropic-beta": "oauth-2025-04-20",
                    "User-Agent": "claude-cli/\(version) (external, cli)"
                ],
                timeout: 10
            )
        )
    }
}
