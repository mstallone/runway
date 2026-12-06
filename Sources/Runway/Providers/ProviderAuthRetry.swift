import Foundation

/// Shared auth-status triage and single-retry fetch (attempt -> refresh on 401/403 -> retry once).
/// Non-auth statuses (2xx, 429, 5xx) pass through untouched for the caller's mapper.
/// `refreshAccessToken` owns provider-specific token loading, refresh, and persistence.
@MainActor
enum ProviderAuthRetry {
    /// The statuses that mean "the token is bad" rather than "the request failed".
    nonisolated static func isAuthFailure(_ response: HTTPResponse) -> Bool {
        response.statusCode == 401 || response.statusCode == 403
    }

    /// Triage a response that should carry a usable body: a 401/403 means the token went bad (throw
    /// `authExpired`), any other non-2xx is a request failure (throw `requestFailed(status)`), and a
    /// 2xx returns without throwing.
    nonisolated static func requireSuccess(
        _ response: HTTPResponse,
        authExpired: Error,
        requestFailed: (Int) -> Error
    ) throws {
        guard !isAuthFailure(response) else { throw authExpired }
        guard (200..<300).contains(response.statusCode) else { throw requestFailed(response.statusCode) }
    }

    /// - Parameters:
    ///   - token: access token for the first attempt.
    ///   - attempt: performs the request with the given token; called at most twice.
    ///   - refreshAccessToken: returns a fresh access token or throws the provider's auth error.
    ///   - connectionFailed: thrown when `attempt` itself fails (transport, not status).
    ///   - authExpired: thrown when the retried request still comes back 401/403.
    static func fetch(
        token: String,
        attempt: (_ accessToken: String) async throws -> HTTPResponse,
        refreshAccessToken: () async throws -> String,
        connectionFailed: Error,
        authExpired: Error
    ) async throws -> HTTPResponse {
        let response: HTTPResponse
        do {
            response = try await attempt(token)
        } catch {
            throw connectionFailed
        }
        guard isAuthFailure(response) else { return response }

        AppLog.debug(.auth, "\(response.statusCode) -> refreshing token, retrying once")
        let refreshed = try await refreshAccessToken()

        let retried: HTTPResponse
        do {
            retried = try await attempt(refreshed)
        } catch {
            throw connectionFailed
        }
        if isAuthFailure(retried) {
            AppLog.warn(.auth, "retry still unauthorized -> auth expired")
            throw authExpired
        }
        return retried
    }
}
