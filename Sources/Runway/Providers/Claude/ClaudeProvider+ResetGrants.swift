import Foundation

extension ClaudeProvider {
    /// Fetches Claude's `cedar_ember` reset grants at most once an hour per login. Runs only after
    /// the plain usage call succeeded, so a failure or 429 here only affects the resets row and
    /// never discards the Session/Weekly bars. If the very first read fails transiently (non-429,
    /// no prior answer yet), the check is left unstamped so the next refresh retries immediately;
    /// a 429 always backs off (at least an hour, or `Retry-After` if longer) so rate-limited
    /// accounts never poll `cedar_ember` every 5 minutes.
    func resolveResetGrantsLine(accessToken: String, usageURL: URL, now: Date) async -> MetricLine? {
        let cached = liveUsageCache.freshResetGrants(at: now)
        if cached.isFresh {
            return cached.line
        }
        let hadPriorAnswer = liveUsageCache.resetGrantsCheck != nil
        do {
            let response = try await usageClient.fetchResetGrants(accessToken: accessToken, usageURL: usageURL)
            if response.statusCode == 429 {
                let retryAfter = ClaudeUsageMapper.parseRetryAfterSeconds(response, now: now)
                let delay = max(ClaudeLiveUsageCache.resetGrantsCheckInterval, TimeInterval(retryAfter ?? 0))
                AppLog.warn(LogTag.plugin("claude"), "reset grants rate-limited (429); backing off for \(Int(delay))s")
                liveUsageCache.recordResetGrants(line: cached.line, at: now, delay: delay)
                return cached.line
            }
            let line = try ClaudeUsageMapper.mapResetGrantsResponse(response, now: now)
            liveUsageCache.recordResetGrants(line: line, at: now)
            return line
        } catch {
            AppLog.warn(LogTag.plugin("claude"), "reset grants read failed: \(error.localizedDescription)")
            if hadPriorAnswer {
                liveUsageCache.recordResetGrants(line: cached.line, at: now)
            }
            return cached.line
        }
    }
}
