import Foundation

/// Slows background polling to `RefreshSetting.exhaustedInterval` (30m) while an account's
/// blocking quota is exhausted with a known future reset time and no overflow budget or sibling
/// model pool remains usable, then snaps back to the normal 5-minute cadence once the reset passes
/// (or on any manual `force: true` refresh).
enum ExhaustedPollingPolicy {
    /// Account-wide limit keys whose exhaustion blocks the entire account until reset.
    /// Model-specific limits (`sonnet`, `fable`) and independent pools (`spark`, `gemini*`,
    /// `nonGemini*`) are excluded here so exhausting one pool keeps normal polling for the rest.
    private static let accountBlockingKeys: Set<String> = ["weekly", "session"]

    /// Independent-pool groupings across providers:
    /// - Antigravity (`gemini`, `nonGemini`) has no shared limit; all pools must be exhausted.
    /// - Codex (`spark`) sits beside a shared limit; if Spark is still usable, keep normal polling.
    private static let independentPoolGroupByKey: [String: String] = [
        "geminiSession": "gemini",
        "geminiWeekly": "gemini",
        "nonGeminiSession": "nonGemini",
        "nonGeminiWeekly": "nonGemini",
        "spark": "spark",
        "sparkWeekly": "spark",
    ]

    /// Returns the future date until which `snapshot` is blocked by an exhausted quota, or `nil`
    /// when the account still has usable quota/overflow/pools, the reset has already passed, or
    /// the snapshot carries an actionable refresh warning that should retry on the normal cadence.
    static func blockingResetDate(
        in snapshot: ProviderSnapshot,
        descriptors: [WidgetDescriptor],
        now: Date
    ) -> Date? {
        if snapshot.warning != nil, snapshot.resolvedWarningAction == .refresh {
            return nil
        }

        var hasSharedBlockingDescriptor = false
        var latestSharedReset: Date?

        for descriptor in descriptors {
            let isSharedBlocking = descriptor.limitResources.contains {
                $0.kind == .consumption && accountBlockingKeys.contains($0.key)
            }
            guard isSharedBlocking else { continue }
            hasSharedBlockingDescriptor = true
            guard let reset = futureExhaustedReset(for: descriptor, in: snapshot, now: now) else { continue }
            if let existing = latestSharedReset {
                if reset > existing { latestSharedReset = reset }
            } else {
                latestSharedReset = reset
            }
        }

        if let latestSharedReset {
            // Keep normal 5-minute polling whenever overflow spend, positive credit balance, or
            // a sibling independent pool (e.g. Codex Spark) is still usable on this account.
            if hasAvailableOverflowOrSiblingPool(in: snapshot, descriptors: descriptors, now: now) {
                return nil
            }
            return latestSharedReset
        }
        guard !hasSharedBlockingDescriptor else { return nil }

        // Providers without a shared account-wide limit (e.g. Antigravity): slow-poll only when
        // every declared independent pool is exhausted, until the earliest pool becomes usable again.
        var declaredPools: Set<String> = []
        var latestResetByPool: [String: Date] = [:]
        for descriptor in descriptors {
            for resource in descriptor.limitResources where resource.kind == .consumption {
                guard let pool = independentPoolGroupByKey[resource.key] else { continue }
                declaredPools.insert(pool)
                guard let reset = futureExhaustedReset(for: descriptor, in: snapshot, now: now) else { continue }
                if let existing = latestResetByPool[pool] {
                    if reset > existing { latestResetByPool[pool] = reset }
                } else {
                    latestResetByPool[pool] = reset
                }
            }
        }
        guard !declaredPools.isEmpty, declaredPools.isSubset(of: Set(latestResetByPool.keys)) else {
            return nil
        }
        return declaredPools.compactMap { latestResetByPool[$0] }.min()
    }

    /// Freshness TTL for a cached snapshot: extends up to `exhaustedTTL` (capped at `resetsAt`)
    /// while the account is blocked by an exhausted quota, and falls back to `defaultTTL` as soon
    /// as the reset time passes.
    static func effectiveTTL(
        for snapshot: ProviderSnapshot,
        referenceDate: Date,
        descriptors: [WidgetDescriptor],
        defaultTTL: TimeInterval,
        exhaustedTTL: TimeInterval = RefreshSetting.exhaustedInterval,
        now: Date
    ) -> TimeInterval {
        guard let resetsAt = blockingResetDate(in: snapshot, descriptors: descriptors, now: now) else {
            return defaultTTL
        }
        let untilReset = resetsAt.timeIntervalSince(referenceDate)
        return max(defaultTTL, min(exhaustedTTL, untilReset))
    }

    /// Staleness threshold for the header's "Outdated" badge.
    ///
    /// Normal snapshots (and failing or rate-limited carry-over snapshots) use `2 × defaultInterval`
    /// (10m). Snapshots that were intentionally slow-polled at fetch time get `scheduledTTL + defaultInterval`
    /// so opening the popover right after `resetsAt` (before the next 5-minute tick lands) does not
    /// flash a false "Outdated" badge, while a missed post-reset refresh still flags promptly.
    static func stalenessThreshold(
        for snapshot: ProviderSnapshot,
        descriptors: [WidgetDescriptor],
        hasActiveError: Bool = false,
        defaultInterval: TimeInterval = RefreshSetting.interval,
        exhaustedInterval: TimeInterval = RefreshSetting.exhaustedInterval
    ) -> TimeInterval {
        let baseThreshold = defaultInterval * 2
        guard !hasActiveError, snapshot.warning == nil else {
            return baseThreshold
        }
        let scheduledTTL = effectiveTTL(
            for: snapshot,
            referenceDate: snapshot.refreshedAt,
            descriptors: descriptors,
            defaultTTL: defaultInterval,
            exhaustedTTL: exhaustedInterval,
            now: snapshot.refreshedAt
        )
        return max(baseThreshold, scheduledTTL + defaultInterval)
    }

    private static func hasAvailableOverflowOrSiblingPool(
        in snapshot: ProviderSnapshot,
        descriptors: [WidgetDescriptor],
        now: Date
    ) -> Bool {
        // Grok's pay-as-you-go badge is not a limit descriptor, so inspect the snapshot line directly.
        if let payg = snapshot.line(label: "Pay as you go"),
           case .badge(_, let text, _, _) = payg,
           text.caseInsensitiveCompare("Disabled") != .orderedSame {
            return true
        }

        var presentPools: Set<String> = []
        var exhaustedPools: Set<String> = []

        for descriptor in descriptors {
            guard let line = snapshot.line(label: descriptor.metricLabel) else { continue }
            for resource in descriptor.limitResources {
                if resource.key == "extraUsage" {
                    switch line {
                    case .progress(_, let used, let limit, _, _, _, _):
                        if limit > 0, used.isFinite, limit.isFinite, used < limit {
                            return true
                        }
                    case .values:
                        // Uncapped extra usage enabled.
                        return true
                    default:
                        break
                    }
                } else if resource.kind == .balance, resource.key != "rateLimitResets" {
                    if case .values(_, let values, _, _, _, _) = line,
                       values.contains(where: { $0.number.isFinite && $0.number > 0 }) {
                        return true
                    }
                } else if let pool = independentPoolGroupByKey[resource.key],
                          case .progress(_, let used, let limit, _, let resetsAt, _, _) = line,
                          limit > 0, used.isFinite, limit.isFinite {
                    presentPools.insert(pool)
                    if used >= limit, let resetsAt, resetsAt > now {
                        exhaustedPools.insert(pool)
                    }
                }
            }
        }

        // Any present sibling pool that is not itself exhausted keeps normal polling active.
        return !presentPools.subtracting(exhaustedPools).isEmpty
    }

    private static func futureExhaustedReset(
        for descriptor: WidgetDescriptor,
        in snapshot: ProviderSnapshot,
        now: Date
    ) -> Date? {
        guard let line = snapshot.line(label: descriptor.metricLabel),
              case .progress(_, let used, let limit, _, let resetsAt, _, _) = line,
              let resetsAt,
              resetsAt > now,
              limit > 0,
              used.isFinite,
              limit.isFinite,
              used >= limit
        else {
            return nil
        }
        return resetsAt
    }
}
