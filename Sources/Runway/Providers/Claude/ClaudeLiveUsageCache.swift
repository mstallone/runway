import CryptoKit
import Foundation

extension ClaudeUsageMapper {
    /// Labels of the lines `mapUsageResponse` builds from the live usage endpoint. Everything else on a
    /// Claude snapshot is recomputed locally (spend tiles, trend) or is a notice. Add a label here when
    /// `mapUsageResponse` gains a row, or that row drops out of the launch-cached limits below.
    static let liveLimitLabels: Set<String> = [
        "Session", "Weekly", "Sonnet", "Fable", "Extra usage spent", resetGrantsLabel
    ]
}

/// Last successful live-usage result and a rate-limit cooldown, carried across refreshes (the provider
/// is a long-lived singleton). `/api/oauth/usage` rate-limits aggressively, so on a 429 the provider
/// serves the last-good bars with a staleness note instead of blanking the dashboard, and skips the
/// live call entirely until the cooldown expires so it doesn't keep hammering an endpoint that's
/// already limiting it.
///
/// All of it is memory-only, so a relaunch starts with no last-good usage. `launchSnapshot` covers
/// that gap: the limits painted from the on-disk snapshot cache stand in for the first 429, but only
/// under the account gate in `launchCachedUsage`.
struct ClaudeLiveUsageCache {
    static let rateLimitCooldown: TimeInterval = 5 * 60
    static let resetGrantsCheckInterval: TimeInterval = 60 * 60

    private var credentialFingerprint: Data?
    private(set) var lastGoodUsage: ClaudeMappedUsage?
    private(set) var rateLimitedUntil: Date?
    /// The last hourly reset-grants answer for the active credential pair. Cleared when the login
    /// changes so one account's grants never leak onto another.
    private(set) var resetGrantsCheck: (nextCheckAt: Date, line: MetricLine?)?
    /// The launch-cached snapshot and the account identity stamped on it (see
    /// `ClaudeProvider.adoptLaunchSnapshot`). Dropped on the first successful live fetch, and as
    /// soon as the card's state file names a different account.
    private var launchSnapshot: (snapshot: ProviderSnapshot, identityKey: String)?

    mutating func holdLaunchSnapshot(_ snapshot: ProviderSnapshot, producedByIdentityKey identityKey: String) {
        launchSnapshot = (snapshot, identityKey)
    }

    /// Cache state belongs to the complete access + refresh credential pair. A login change therefore
    /// clears both last-good usage and cooldown, even when the two accounts share an access token.
    /// The launch snapshot is bound to the account instead of the token pair (a relaunch usually
    /// meets a rotated token), so it survives a rotation and goes only when the account changes.
    mutating func activate(for state: ClaudeCredentialState) {
        if let launchSnapshot,
           let currentIdentityKey = state.stateFileIdentityKey,
           currentIdentityKey != launchSnapshot.identityKey
        {
            AppLog.info(LogTag.plugin("claude"), "login changed since launch; dropping launch-cached limits")
            self.launchSnapshot = nil
        }
        let fingerprint = Self.fingerprint(state.oauth)
        guard credentialFingerprint != fingerprint else { return }
        credentialFingerprint = fingerprint
        lastGoodUsage = nil
        rateLimitedUntil = nil
        resetGrantsCheck = nil
    }

    mutating func recordResetGrants(
        line: MetricLine?,
        at now: Date,
        delay: TimeInterval = ClaudeLiveUsageCache.resetGrantsCheckInterval
    ) {
        resetGrantsCheck = (nextCheckAt: now.addingTimeInterval(delay), line: line)
    }

    /// Returns the cached reset-grants line (with lapsed grants pruned) when the last check is
    /// still within its backoff window, or `isFresh == false` when a fresh read is due.
    func freshResetGrants(at now: Date) -> (isFresh: Bool, line: MetricLine?) {
        guard let check = resetGrantsCheck else { return (false, nil) }
        let pruned = check.line.flatMap { ClaudeUsageMapper.droppingLapsedResetGrants(from: [$0], now: now).first }
        let isFresh = now < check.nextCheckAt
        return (isFresh, pruned)
    }

    mutating func recordLiveUsage(_ mapped: ClaudeMappedUsage) {
        lastGoodUsage = mapped
        rateLimitedUntil = nil
        launchSnapshot = nil
    }

    mutating func startCooldown(until: Date) {
        rateLimitedUntil = until
    }

    /// Last-good usage with an appended staleness note when we have it; before the first successful
    /// fetch of this run, the launch-cached limits when their account gate passes (see
    /// `launchCachedUsage`); otherwise the plain rate-limited badge. Both sources
    /// hold only clean live-limit lines (never a rate-limited snapshot), so the note is never
    /// duplicated and no stale spend tiles ride along — the provider appends those fresh after this
    /// returns.
    func rateLimitedUsage(
        for state: ClaudeCredentialState,
        retryAfterSeconds: Int?,
        cooldownActive: Bool,
        now: Date
    ) -> ClaudeMappedUsage {
        let credentials = state.displayOAuth
        let lastGood = lastGoodUsage
        let fallback = lastGood ?? launchCachedUsage(for: state, now: now)
        let serving = lastGood != nil ? "last-good usage" : fallback != nil ? "launch-cached limits" : "badge"
        AppLog.info(LogTag.plugin("claude"), "rate-limited (\(cooldownActive ? "cooldown active, " : "")serving \(serving))")
        guard var mapped = fallback else {
            var badge = ClaudeUsageMapper.rateLimitedUsage(credentials: credentials, retryAfterSeconds: retryAfterSeconds)
            badge.extraUsageDisabled = launchExtraUsageDisabled(for: state)
            return badge
        }
        // The cached mapping's plan is from fetch time; the tier can change during a long cooldown,
        // so re-derive it from the credentials the caller just loaded.
        mapped.plan = ClaudeUsageMapper.formatPlan(
            subscriptionType: credentials.subscriptionType,
            rateLimitTier: credentials.rateLimitTier
        )
        mapped.lines = ClaudeUsageMapper.droppingLapsedResetGrants(from: mapped.lines, now: now)
        mapped.lines.append(ClaudeUsageMapper.rateLimitedNote(retryAfterSeconds: retryAfterSeconds))
        mapped.warning = ClaudeUsageMapper.rateLimitedWarning(retryAfterSeconds: retryAfterSeconds)
        // Last-good usage is a clean fetch, so its action is `.refresh`; the rate-limit notice replacing
        // its warning must carry `.wait` with it or the triangle stays clickable on stale bars.
        mapped.warningAction = .wait
        return mapped
    }

    /// The launch-cached limits a rate-limited refresh may show when there is no last-good usage,
    /// or `nil` to fall back to the bare badge.
    ///
    /// Runway never asks Anthropic which account a token belongs to, so the gate is local evidence
    /// that the login being rate-limited is the one that produced the cache:
    /// - the store only hands over an entry whose account stamp equals the card's launch identity;
    /// - `state` must be the login Claude Code's state file describes (`stateFileIdentityKey` is set
    ///   on the highest-priority stored login only, never on a fallback, Desktop, or environment
    ///   candidate), and the state file read with these credentials must still name that account.
    ///
    /// Only live-limit windows whose reset is still ahead are reused, so nothing outlives its own
    /// window: a row with no reset time (Extra Usage values, a Session that has not started) is never
    /// carried, and a window whose reset has passed is dropped rather than shown with its pre-reset
    /// value. When the saved snapshot recorded Extra Usage as turned off via `applicableMetricIDs`,
    /// that off state IS carried so the row stays hidden until a live fetch confirms otherwise (this
    /// relies on `<providerID>.extra` being the only metric ID `ClaudeProvider` ever omits from
    /// `applicableMetricIDs`). Rate Limit Resets follows the same rule per reset: only resets whose
    /// deadline is still ahead are carried, and the row goes when none is left. Spend tiles are
    /// recomputed by the provider and an old notice is not replayed. The result keeps the cached
    /// snapshot's own time, never the time of the 429.
    func launchCachedUsage(for state: ClaudeCredentialState, now: Date) -> ClaudeMappedUsage? {
        guard let launchSnapshot,
              state.stateFileIdentityKey == launchSnapshot.identityKey
        else { return nil }
        let cached = ClaudeUsageMapper.droppingLapsedResetGrants(from: launchSnapshot.snapshot.lines, now: now)
        let lines = cached.compactMap { line -> MetricLine? in
            guard ClaudeUsageMapper.liveLimitLabels.contains(line.label) else { return nil }
            switch line {
            case .progress(_, _, _, _, let resetsAt?, _, _):
                return resetsAt > now ? line : nil
            case .values(let label, var values, let colorHex, let expiries, _, _)
                where label == ClaudeUsageMapper.resetGrantsLabel && !expiries.isEmpty && !values.isEmpty:
                // A reset without a deadline has no expiry entry and nothing would ever bound it,
                // so the carried count is exactly the dated resets still ahead.
                values[0].number = Double(expiries.count)
                return .values(label: label, values: values, colorHex: colorHex, expiriesAt: expiries)
            default:
                return nil
            }
        }
        guard !lines.isEmpty else { return nil }
        return ClaudeMappedUsage(
            plan: launchSnapshot.snapshot.plan,
            lines: lines,
            limitsFetchedAt: launchSnapshot.snapshot.refreshedAt,
            limitsIdentityKey: launchSnapshot.identityKey,
            extraUsageDisabled: launchExtraUsageDisabled(for: state)
        )
    }

    private func launchExtraUsageDisabled(for state: ClaudeCredentialState) -> Bool {
        guard let launchSnapshot,
              state.stateFileIdentityKey == launchSnapshot.identityKey,
              let applicable = launchSnapshot.snapshot.applicableMetricIDs
        else { return false }
        return !applicable.contains("\(launchSnapshot.snapshot.providerID).extra")
    }

    private static func fingerprint(_ credentials: ClaudeOAuth) -> Data {
        let access = Data((credentials.accessToken ?? "").utf8)
        let refresh = Data((credentials.refreshToken ?? "").utf8)
        var pair = Data(SHA256.hash(data: access))
        pair.append(contentsOf: SHA256.hash(data: refresh))
        return Data(SHA256.hash(data: pair))
    }
}
