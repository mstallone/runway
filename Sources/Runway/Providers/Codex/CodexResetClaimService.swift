import Foundation
import SwiftUI

/// The outcome of a reset-credit claim, as the resets popover renders it — the consume endpoint's four
/// `code` values collapsed to what the user needs to know (`reset` and `already_redeemed` are both
/// "claimed": the latter is the idempotency key doing its job on a retry), plus a transport/HTTP
/// `.failed`.
enum ResetClaimOutcome: Equatable, Sendable {
    case success
    case nothingToReset
    case noCredit
    case failed
}

/// Claims one Codex rate-limit reset credit by explicit credit id with a caller idempotency key.
/// Re-fetches the credit list at claim time to match by expiry instant (avoiding stale ids and
/// reporting `.noCredit` if claimed elsewhere), then awaits a forced Codex refresh on success.
@MainActor
final class CodexResetClaimService {
    typealias Credentials = (accessToken: String, accountID: String?)

    private let usageClient: CodexUsageClient
    private let credentialCandidates: (_ allowKeychainInteraction: Bool) async -> [Credentials]
    private let refreshAfterClaim: () async -> Void
    private let interactiveCredentialTimeout: TimeInterval
    /// The credit id each idempotency key was matched to, kept for the key's retries: if a consume
    /// succeeded but its response was lost, the credit is gone from a re-fetched list — a fresh match
    /// would misread the retry as "no longer available" instead of replaying the POST and letting the
    /// server answer `already_redeemed`. Session-lived, keyed by the popover's per-credit UUIDs.
    private var matchedCreditIDs: [String: String] = [:]

    /// Test seam: injected credential candidates and refresh hook, the same `usageClient` the requests
    /// go through. Candidates are tried in order until one authenticates (see `claim`).
    init(
        usageClient: CodexUsageClient,
        credentialCandidates: @escaping (_ allowKeychainInteraction: Bool) async -> [Credentials],
        refreshAfterClaim: @escaping () async -> Void = {},
        interactiveCredentialTimeout: TimeInterval = WidgetDataStore.defaultProviderRefreshTimeout
    ) {
        precondition(interactiveCredentialTimeout > 0)
        self.usageClient = usageClient
        self.credentialCandidates = credentialCandidates
        self.refreshAfterClaim = refreshAfterClaim
        self.interactiveCredentialTimeout = interactiveCredentialTimeout
    }

    /// Production wiring: shares the Codex provider's auth store and usage client, so credential
    /// selection can't drift from `refresh()` — every usable candidate in the provider's order (files
    /// first, then keychain), and `claim` falls back across them on an auth rejection the same way the
    /// provider's probe does. No token refresh here: Runway never rotates Codex tokens, and the claim
    /// runs seconds after a successful usage fetch, so a candidate that still fails auth is
    /// genuinely dead and the next one is the right move.
    convenience init(
        authStore: CodexAuthStore,
        usageClient: CodexUsageClient,
        refreshAfterClaim: @escaping () async -> Void
    ) {
        self.init(
            usageClient: usageClient,
            credentialCandidates: { allowKeychainInteraction in
                var candidates = authStore.loadAuthCandidates()
                // Don't touch the Keychain at all while a usable file credential exists. The read
                // is a synchronous securityd round trip, so a wedged securityd would otherwise
                // block this claim indefinitely — leaving the row on "Resetting…" — even though the
                // file credential could have completed it on its own.
                if !allowKeychainInteraction, candidates.contains(where: \.hasUsableAccessToken) {
                    return candidates.compactMap { candidate in
                        guard candidate.hasUsableAccessToken, let token = candidate.auth.tokens?.accessToken else {
                            return nil
                        }
                        return (token, candidate.auth.tokens?.accountID)
                    }
                }
                // Claiming a reset credit is an explicit user action, so — like a manual refresh —
                // it may ask macOS to approve a protected keyring item. The caller only sets the
                // flag once the file credentials have actually been rejected, so a user whose
                // auth.json works never sees a dialog.
                let keychainLoad = await loadOffMainActor {
                    authStore.loadKeychainCredentials(allowKeychainInteraction: allowKeychainInteraction)
                }
                if case .permissionRequired = keychainLoad {
                    AppLog.warn(
                        LogTag.auth("codex"),
                        "reset claim could not read the Codex keyring item; approve it for Runway and try again"
                    )
                } else if case .connectRequired = keychainLoad {
                    AppLog.info(
                        LogTag.auth("codex"),
                        "reset claim deferred the Codex keyring read; connect the login and try again"
                    )
                }
                if let keychain = keychainLoad.state {
                    candidates.append(keychain)
                }
                return candidates.compactMap { candidate in
                    guard candidate.hasUsableAccessToken, let token = candidate.auth.tokens?.accessToken else {
                        return nil
                    }
                    return (token, candidate.auth.tokens?.accountID)
                }
            },
            refreshAfterClaim: refreshAfterClaim
        )
    }

    /// Claims the credit expiring at `expiry`. Never throws — every failure mode is logged loudly and
    /// collapsed to an outcome the popover can render.
    func claim(creditExpiringAt expiry: Date, redeemRequestID: String) async -> ResetClaimOutcome {
        // Prompt-free first, so a user whose `auth.json` works never sees a dialog and the happy
        // path costs exactly the same requests as before.
        let candidates = await credentialCandidates(false)
        let attempt = await claim(
            creditExpiringAt: expiry,
            redeemRequestID: redeemRequestID,
            candidates: candidates
        )
        // Only auth exhaustion justifies a Keychain dialog; timeouts and 5xx responses do not.
        guard attempt.allRejected else { return attempt.outcome }

        // Every local credential was refused. A file token can be structurally fine and still be
        // dead, and the protected keyring item may hold the live one — so for this explicit user
        // action, ask for approval and try once more with whatever that adds.
        guard let approved = await interactiveCredentialCandidates() else {
            AppLog.warn(
                LogTag.plugin("codex"),
                "reset claim: timed out waiting for interactive Keychain credentials after "
                    + "\(Int(interactiveCredentialTimeout * 1000))ms"
            )
            return .failed
        }
        let seen = Set(candidates.map { "\($0.accessToken)|\($0.accountID ?? "")" })
        let fresh = approved.filter { !seen.contains("\($0.accessToken)|\($0.accountID ?? "")") }
        guard !fresh.isEmpty else { return attempt.outcome }
        AppLog.info(LogTag.plugin("codex"), "reset claim: retrying with a newly approved credential")
        return await claim(
            creditExpiringAt: expiry,
            redeemRequestID: redeemRequestID,
            candidates: fresh
        ).outcome
    }

    /// Applies the provider timeout ceiling to an interactive credential read so a claim queued
    /// behind an abandoned approval dialog cannot hang forever. Cancellation reaches
    /// `loadOffMainActor` to drop queued reads; the task is not awaited after losing the race.
    private func interactiveCredentialCandidates() async -> [Credentials]? {
        await withCheckedContinuation { continuation in
            final class RaceState {
                var resumed = false
                var watchdog: Task<Void, Never>?
            }
            let state = RaceState()
            let credentialTask = Task {
                let candidates = await credentialCandidates(true)
                guard !state.resumed else { return }
                state.resumed = true
                state.watchdog?.cancel()
                continuation.resume(returning: candidates)
            }
            state.watchdog = Task { [interactiveCredentialTimeout] in
                try? await Task.sleep(for: .seconds(interactiveCredentialTimeout))
                guard !state.resumed, !Task.isCancelled else { return }
                state.resumed = true
                credentialTask.cancel()
                continuation.resume(returning: nil)
            }
        }
    }

    /// `allRejected` is true only when every credential was refused as unauthenticated — the sole
    /// case where asking for Keychain approval could change the answer. A timeout, a 5xx, or a
    /// non-auth consume failure must never raise a dialog.
    private func claim(
        creditExpiringAt expiry: Date,
        redeemRequestID: String,
        candidates: [Credentials]
    ) async -> (outcome: ResetClaimOutcome, allRejected: Bool) {
        guard !candidates.isEmpty else {
            AppLog.error(LogTag.plugin("codex"), "reset claim: no usable Codex credentials")
            // Nothing local at all: an approved keyring item is exactly what could supply one.
            return (.failed, true)
        }

        // A retry of an idempotency key that already matched replays the exact same (key, credit) pair
        // instead of re-matching: after a consume whose response was lost, the credit is no longer in
        // the list, and only the replay lets the server's `already_redeemed` prove the claim landed.
        let creditID: String
        var preferredCandidates = candidates
        if let replayID = matchedCreditIDs[redeemRequestID] {
            creditID = replayID
        } else {
            switch await matchCredit(expiringAt: expiry, candidates: candidates) {
            case .allRejected:
                return (.failed, true)
            case .matched(let id, let authenticated):
                creditID = id
                matchedCreditIDs[redeemRequestID] = id
                // Lead with the credential that just authenticated the list fetch. Deduplicate by the
                // full (token, account) pair — ChatGPT-Account-Id changes what a token is authorized
                // for, so a same-token candidate with a different account is a distinct fallback.
                preferredCandidates = [authenticated] + candidates.filter {
                    $0.accessToken != authenticated.accessToken || $0.accountID != authenticated.accountID
                }
            case .noCredit:
                // Not an error: the credit was claimed elsewhere (CLI/web) or expired since the popover
                // rendered. The refresh reconciles the timeline with reality.
                AppLog.warn(LogTag.plugin("codex"), "reset claim: no available credit matches the picked expiry")
                await refreshAfterClaim()
                return (.noCredit, false)
            case .failed:
                return (.failed, false)
            }
        }

        let consumed = await consume(
            creditID: creditID, redeemRequestID: redeemRequestID, candidates: preferredCandidates
        )
        if consumed.outcome != .failed {
            // The world changed (or turned out different from the snapshot): refresh before returning,
            // so the result banner appears over already-reconciled meters and credit count.
            await refreshAfterClaim()
        }
        return consumed
    }

    /// POSTs the consume, falling back across credential candidates on an auth rejection (401/403).
    /// Safe to repeat: every attempt carries the same idempotency key, so at most one credit is ever
    /// spent no matter how many candidates are tried.
    private func consume(
        creditID: String, redeemRequestID: String, candidates: [Credentials]
    ) async -> (outcome: ResetClaimOutcome, allRejected: Bool) {
        var lastRejection: Int?
        for credentials in candidates {
            let response: HTTPResponse
            do {
                response = try await usageClient.consumeResetCredit(
                    accessToken: credentials.accessToken,
                    accountID: credentials.accountID,
                    creditID: creditID,
                    redeemRequestID: redeemRequestID
                )
            } catch {
                AppLog.error(LogTag.plugin("codex"), "reset claim: consume request failed: \(error.localizedDescription)")
                return (.failed, false)
            }
            if ProviderAuthRetry.isAuthFailure(response) {
                lastRejection = response.statusCode
                continue
            }
            let outcome = Self.outcome(fromConsume: response)
            if outcome == .failed {
                AppLog.error(
                    LogTag.plugin("codex"),
                    "reset claim: consume failed (\(response.statusCode)): "
                        + LogRedaction.bodyPreview(String(decoding: response.body, as: UTF8.self), limit: 300)
                )
            }
            return (outcome, false)
        }
        AppLog.error(LogTag.plugin("codex"), "reset claim: consume rejected for every credential (last: \(lastRejection.map(String.init) ?? "none"))")
        return (.failed, true)
    }

    private enum MatchResult {
        case matched(creditID: String, credentials: Credentials)
        case noCredit
        /// Every candidate was rejected as unauthenticated (401/403) — the only failure where a
        /// credential Runway cannot read yet might be the one that works.
        case allRejected
        case failed
    }

    /// Fresh credit list (safe GET) → the id of the credit the user picked, matched by expiry. Tries
    /// each credential candidate in order, moving on when one is rejected as unauthenticated (401/403)
    /// — the same fallback the provider's probe applies — so a stale first auth file can't strand the
    /// claim while the dashboard works off a later one.
    private func matchCredit(expiringAt expiry: Date, candidates: [Credentials]) async -> MatchResult {
        var lastFailure = "no credential candidate authenticated"
        for credentials in candidates {
            let list: HTTPResponse
            do {
                list = try await usageClient.fetchResetCredits(
                    accessToken: credentials.accessToken, accountID: credentials.accountID
                )
            } catch {
                AppLog.error(LogTag.plugin("codex"), "reset claim: credit list fetch failed: \(error.localizedDescription)")
                return .failed
            }
            if ProviderAuthRetry.isAuthFailure(list) {
                lastFailure = "credit list fetch rejected (\(list.statusCode))"
                continue
            }
            guard (200..<300).contains(list.statusCode), let body = ProviderParse.jsonObject(list.body) else {
                AppLog.error(LogTag.plugin("codex"), "reset claim: credit list fetch failed (\(list.statusCode))")
                return .failed
            }
            do {
                guard let id = try Self.creditID(in: body, expiringAt: expiry) else { return .noCredit }
                return .matched(creditID: id, credentials: credentials)
            } catch {
                AppLog.error(LogTag.plugin("codex"), "reset claim: invalid or ambiguous credit list")
                return .failed
            }
        }
        AppLog.error(LogTag.plugin("codex"), "reset claim: \(lastFailure)")
        return .allRejected
    }

    /// Only a definite absence returns nil. A failed lookup must leave the displayed credit intact.
    static func creditID(in body: [String: Any], expiringAt expiry: Date) throws -> String? {
        guard let credits = body["credits"] as? [[String: Any]] else { throw CodexUsageError.invalidResponse }
        var available = 0
        var nearbyUnavailable: [Date] = []
        var nearby: [(date: Date, id: String)] = []
        for credit in credits {
            switch (credit["status"] ?? "available") as? String {
            case "available":
                available += 1
            case "redeemed", "redeeming", "consumed", "expired":
                if let date = CodexUsageMapper.parseExpiry(credit["expires_at"]),
                   abs(date.timeIntervalSince(expiry)) < 1 {
                    nearbyUnavailable.append(date)
                }
                continue
            default:
                throw CodexUsageError.invalidResponse
            }
            if credit["expires_at"] is NSNull { continue } // Non-expiring credit.
            guard let date = CodexUsageMapper.parseExpiry(credit["expires_at"]) else {
                throw CodexUsageError.invalidResponse
            }
            guard abs(date.timeIntervalSince(expiry)) < 1 else { continue }
            guard let id = credit["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CodexUsageError.invalidResponse
            }
            nearby.append((date, id))
        }
        guard let count = ProviderParse.nonnegativeInt(body["available_count"] ?? available),
              count >= available else { throw CodexUsageError.invalidResponse }
        if let exact = nearby.first(where: { $0.date == expiry }) { return exact.id }
        // A partial list cannot establish either absence or a unique approximate match.
        guard count == available else { throw CodexUsageError.invalidResponse }
        if nearby.isEmpty || nearbyUnavailable.contains(expiry) { return nil }
        // Cached expiries lose fractional seconds. An unavailable credit can match that same second.
        guard nearby.count == 1, nearbyUnavailable.isEmpty else { throw CodexUsageError.invalidResponse }
        return nearby.first?.id
    }

    /// Collapses a consume response to the popover's outcome. All four protocol codes arrive as HTTP
    /// 200 — the outcome is in the body — so a non-2xx or an unrecognized code is `.failed`.
    static func outcome(fromConsume response: HTTPResponse) -> ResetClaimOutcome {
        guard (200..<300).contains(response.statusCode),
              let body = ProviderParse.jsonObject(response.body),
              let code = body["code"] as? String
        else {
            return .failed
        }
        switch code {
        case "reset", "already_redeemed":
            return .success
        case "nothing_to_reset":
            return .nothingToReset
        case "no_credit":
            return .noCredit
        default:
            return .failed
        }
    }
}

/// Exact-card routing for the app's only provider write. Every Codex card owns a service built from
/// that runtime's scoped auth store and HTTP client; a row can therefore never claim a reset against
/// whichever Codex login happened to be registered first.
@MainActor
final class CodexResetClaimRouter {
    private let servicesByProviderID: [String: CodexResetClaimService]

    init(servicesByProviderID: [String: CodexResetClaimService]) {
        self.servicesByProviderID = servicesByProviderID
    }

    func service(for providerID: String) -> CodexResetClaimService? {
        servicesByProviderID[providerID]
    }
}

/// Hands the claim service to the resets popover through the environment: `nil` (the default — previews,
/// share-card renders, reorder previews) renders the timeline read-only with no "Use" affordance.
private struct CodexResetClaimServiceKey: EnvironmentKey {
    static let defaultValue: CodexResetClaimService? = nil
}

extension EnvironmentValues {
    var codexResetClaim: CodexResetClaimService? {
        get { self[CodexResetClaimServiceKey.self] }
        set { self[CodexResetClaimServiceKey.self] = newValue }
    }
}
