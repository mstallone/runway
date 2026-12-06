import XCTest
@testable import Runway

final class ExhaustedPollingPolicyTests: XCTestCase {
    @MainActor
    private final class CountingRuntime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var fetchCount = 0
        var nextSnapshot: () -> ProviderSnapshot

        init(
            provider: Provider,
            descriptors: [WidgetDescriptor],
            nextSnapshot: @escaping () -> ProviderSnapshot
        ) {
            self.provider = provider
            self.widgetDescriptors = descriptors
            self.nextSnapshot = nextSnapshot
        }

        func refresh() async -> ProviderSnapshot {
            fetchCount += 1
            return nextSnapshot()
        }
    }

    private func makeLimitDescriptor(
        id: String,
        providerID: String = "claude",
        label: String,
        limitKey: String
    ) -> WidgetDescriptor {
        WidgetDescriptor(
            id: id,
            providerID: providerID,
            metricLabel: label,
            sample: WidgetData(title: label, icon: .providerMark(providerID), kind: .percent, used: 0, limit: 100)
        )
        .exportingLimit(limitKey, unit: "percent")
    }

    func testWeeklyOrSessionExhaustionExtendsTTLToThirtyMinutesUntilReset() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let session = makeLimitDescriptor(id: "claude.session", label: "Session", limitKey: "session")
        let weekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")
        let descriptors = [session, weekly]

        let weeklyReset = now.addingTimeInterval(4 * 86_400)
        let sessionReset = now.addingTimeInterval(2 * 3_600)

        let weeklyExhausted = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [
                .progress(label: "Session", used: 100, limit: 100, format: .percent, resetsAt: sessionReset),
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: weeklyReset),
            ],
            refreshedAt: now
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.blockingResetDate(in: weeklyExhausted, descriptors: descriptors, now: now),
            weeklyReset
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.effectiveTTL(
                for: weeklyExhausted,
                referenceDate: now,
                descriptors: descriptors,
                defaultTTL: 300,
                exhaustedTTL: 1800,
                now: now
            ),
            1800
        )

        // Session exhausted alone (while weekly still has room) also slows polling until session resets.
        let sessionOnly = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [
                .progress(label: "Session", used: 100, limit: 100, format: .percent, resetsAt: sessionReset),
                .progress(label: "Weekly", used: 40, limit: 100, format: .percent, resetsAt: weeklyReset),
            ],
            refreshedAt: now
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.blockingResetDate(in: sessionOnly, descriptors: descriptors, now: now),
            sessionReset
        )
    }

    func testImminentResetCapsTTLAndSnapsBackToNormalCadenceAfterReset() {
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let resetsAt = checkedAt.addingTimeInterval(12 * 60)
        let weekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")
        let snapshot = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
            refreshedAt: checkedAt
        )

        // 10m in (2m before reset): capped at 12m (resetsAt - checkedAt), not 30m.
        let beforeReset = checkedAt.addingTimeInterval(10 * 60)
        XCTAssertEqual(
            ExhaustedPollingPolicy.effectiveTTL(
                for: snapshot,
                referenceDate: checkedAt,
                descriptors: [weekly],
                defaultTTL: 300,
                exhaustedTTL: 1800,
                now: beforeReset
            ),
            12 * 60
        )

        // At/after reset: snaps immediately back to default 5m TTL.
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(in: snapshot, descriptors: [weekly], now: resetsAt)
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.effectiveTTL(
                for: snapshot,
                referenceDate: checkedAt,
                descriptors: [weekly],
                defaultTTL: 300,
                exhaustedTTL: 1800,
                now: resetsAt
            ),
            300
        )
    }

    func testModelSpecificAndIndependentPoolExhaustionKeepNormalCadenceUnlessAllPoolsExhausted() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let resetA = now.addingTimeInterval(3 * 3_600)
        let resetB = now.addingTimeInterval(5 * 3_600)

        // Claude with only Sonnet exhausted stays on 5m polling.
        let claudeWeekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")
        let claudeSonnet = makeLimitDescriptor(id: "claude.sonnet", label: "Sonnet", limitKey: "sonnet")
        let sonnetOnly = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [
                .progress(label: "Weekly", used: 50, limit: 100, format: .percent, resetsAt: resetB),
                .progress(label: "Sonnet", used: 100, limit: 100, format: .percent, resetsAt: resetA),
            ],
            refreshedAt: now
        )
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(
                in: sonnetOnly,
                descriptors: [claudeWeekly, claudeSonnet],
                now: now
            )
        )

        // Antigravity: only Gemini exhausted keeps 5m; both Gemini and non-Gemini exhausted slows until earlier reset.
        let gemini = makeLimitDescriptor(id: "ag.gemini", providerID: "antigravity", label: "Gemini", limitKey: "geminiWeekly")
        let nonGemini = makeLimitDescriptor(id: "ag.claude", providerID: "antigravity", label: "Claude", limitKey: "nonGeminiWeekly")
        let onePool = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: [
                .progress(label: "Gemini", used: 100, limit: 100, format: .percent, resetsAt: resetA),
                .progress(label: "Claude", used: 20, limit: 100, format: .percent, resetsAt: resetB),
            ],
            refreshedAt: now
        )
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(in: onePool, descriptors: [gemini, nonGemini], now: now)
        )

        let bothPools = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: [
                .progress(label: "Gemini", used: 100, limit: 100, format: .percent, resetsAt: resetB),
                .progress(label: "Claude", used: 100, limit: 100, format: .percent, resetsAt: resetA),
            ],
            refreshedAt: now
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.blockingResetDate(in: bothPools, descriptors: [gemini, nonGemini], now: now),
            resetA
        )
    }

    func testRefreshableWarningKeepsNormalCadenceWhileWaitWarningHonorsSlowPoll() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let resetsAt = now.addingTimeInterval(3 * 86_400)
        let weekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")

        let refreshWarning = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
            refreshedAt: now,
            warning: "Temporary issue",
            warningAction: .refresh
        )
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(in: refreshWarning, descriptors: [weekly], now: now)
        )

        let waitWarning = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
            refreshedAt: now,
            warning: "Rate limited by Anthropic",
            warningAction: .wait
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.blockingResetDate(in: waitWarning, descriptors: [weekly], now: now),
            resetsAt
        )
    }

    @MainActor
    func testWidgetDataStoreSlowPollsExhaustedProviderAndSuppressesFalseOutdatedTag() async {
        let suite = "runway.tests.exhaustedpolling.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        let resetsAt = currentNow.addingTimeInterval(45 * 60)

        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let weekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")
        let runtime = CountingRuntime(provider: provider, descriptors: [weekly]) {
            ProviderSnapshot(
                providerID: "claude",
                displayName: "Claude",
                lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
                refreshedAt: currentNow
            )
        }
        let registry = WidgetRegistry(providers: [provider], descriptors: [weekly])
        let cache = ProviderSnapshotCache(
            userDefaults: defaults,
            storageKey: "snapshots",
            ttl: RefreshSetting.interval,
            now: { currentNow }
        )
        let store = WidgetDataStore(
            registry: registry,
            providers: [runtime],
            cache: cache,
            defaults: defaults,
            now: { currentNow }
        )

        // Initial launch fetch runs once.
        let initial = await store.refresh(providerID: "claude")
        XCTAssertEqual(initial, .refreshed)
        XCTAssertEqual(runtime.fetchCount, 1)

        // 15 minutes later (past normal 5m TTL, before 30m exhausted TTL): cache hit, no Outdated tag.
        currentNow = currentNow.addingTimeInterval(15 * 60)
        let mid = await store.refresh(providerID: "claude")
        XCTAssertEqual(mid, .cacheHit)
        XCTAssertEqual(runtime.fetchCount, 1)
        XCTAssertNil(store.stalenessHint(for: "claude"))

        // Manual force refresh always bypasses slow-poll cache.
        let forced = await store.refresh(providerID: "claude", force: true)
        XCTAssertEqual(forced, .refreshed)
        XCTAssertEqual(runtime.fetchCount, 2)

        // 29 minutes after forced fetch (still 1 minute before reset): cache hit.
        currentNow = currentNow.addingTimeInterval(29 * 60)
        let justBeforeReset = await store.refresh(providerID: "claude")
        XCTAssertEqual(justBeforeReset, .cacheHit)
        XCTAssertEqual(runtime.fetchCount, 2)

        // 2 minutes later (now 1 minute past resetsAt): snaps back immediately and fetches!
        currentNow = currentNow.addingTimeInterval(2 * 60)
        let afterReset = await store.refresh(providerID: "claude")
        XCTAssertEqual(afterReset, .refreshed)
        XCTAssertEqual(runtime.fetchCount, 3)
    }

    func testOverflowBudgetPositiveBalanceOrUsableSiblingPoolKeepsNormalCadence() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let resetsAt = now.addingTimeInterval(3 * 86_400)

        // Claude with extra usage enabled and remaining budget stays on 5m polling.
        let claudeWeekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")
        let claudeExtra = WidgetDescriptor(
            id: "claude.extra",
            providerID: "claude",
            metricLabel: "Extra usage spent",
            sample: WidgetData(title: "Extra Usage", icon: .providerMark("claude"), kind: .dollars, used: 0, limit: 100)
        )
        .exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars))

        let claudeWithRemainingExtra = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .progress(label: "Extra usage spent", used: 12, limit: 100, format: .dollars),
            ],
            refreshedAt: now
        )
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(
                in: claudeWithRemainingExtra,
                descriptors: [claudeWeekly, claudeExtra],
                now: now
            )
        )

        // Once extra usage hits its cap too, slow polling engages.
        let claudeWithExhaustedExtra = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .progress(label: "Extra usage spent", used: 100, limit: 100, format: .dollars),
            ],
            refreshedAt: now
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.blockingResetDate(
                in: claudeWithExhaustedExtra,
                descriptors: [claudeWeekly, claudeExtra],
                now: now
            ),
            resetsAt
        )

        // Codex with main weekly exhausted but Spark still usable keeps 5m polling.
        let codexWeekly = makeLimitDescriptor(id: "codex.weekly", providerID: "codex", label: "Weekly", limitKey: "weekly")
        let codexSpark = makeLimitDescriptor(id: "codex.spark", providerID: "codex", label: "Spark", limitKey: "sparkWeekly")
        let codexCredits = WidgetDescriptor(
            id: "codex.credits",
            providerID: "codex",
            metricLabel: "Credits",
            sample: WidgetData(title: "Credits", icon: .providerMark("codex"), kind: .count, used: 0)
        )
        .exportingLimit("credits", kind: .balance, unit: "credits", source: .value(kind: .count, label: "credits"))
        let codexResets = WidgetDescriptor(
            id: "codex.resets",
            providerID: "codex",
            metricLabel: "Rate Limit Resets",
            sample: WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"), kind: .count, used: 0)
        )
        .exportingLimit("rateLimitResets", kind: .balance, unit: "resets", source: .value(kind: .count, label: "available"))

        let codexWithUsableSpark = ProviderSnapshot(
            providerID: "codex",
            displayName: "Codex",
            lines: [
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .progress(label: "Spark", used: 25, limit: 100, format: .percent, resetsAt: resetsAt),
            ],
            refreshedAt: now
        )
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(
                in: codexWithUsableSpark,
                descriptors: [codexWeekly, codexSpark, codexCredits, codexResets],
                now: now
            )
        )

        // Codex with positive credits keeps 5m polling; rateLimitResets alone does not.
        let codexWithCredits = ProviderSnapshot(
            providerID: "codex",
            displayName: "Codex",
            lines: [
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .values(label: "Credits", values: [MetricValue(number: 50, kind: .count, label: "credits")]),
            ],
            refreshedAt: now
        )
        XCTAssertNil(
            ExhaustedPollingPolicy.blockingResetDate(
                in: codexWithCredits,
                descriptors: [codexWeekly, codexSpark, codexCredits, codexResets],
                now: now
            )
        )

        let codexWithOnlyResetCredits = ProviderSnapshot(
            providerID: "codex",
            displayName: "Codex",
            lines: [
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .values(label: "Rate Limit Resets", values: [MetricValue(number: 3, kind: .count, label: "available")]),
            ],
            refreshedAt: now
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.blockingResetDate(
                in: codexWithOnlyResetCredits,
                descriptors: [codexWeekly, codexSpark, codexCredits, codexResets],
                now: now
            ),
            resetsAt
        )

        // Grok pay-as-you-go enabled keeps 5m polling; "Disabled" allows slow polling.
        let grokWeekly = makeLimitDescriptor(id: "grok.weekly", providerID: "grok", label: "Weekly limit", limitKey: "weekly")
        let grokPaygOn = ProviderSnapshot(
            providerID: "grok",
            displayName: "Grok",
            lines: [
                .progress(label: "Weekly limit", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .badge(label: "Pay as you go", text: "$50 cap", colorHex: "#22c55e"),
            ],
            refreshedAt: now
        )
        XCTAssertNil(ExhaustedPollingPolicy.blockingResetDate(in: grokPaygOn, descriptors: [grokWeekly], now: now))

        let grokPaygOff = ProviderSnapshot(
            providerID: "grok",
            displayName: "Grok",
            lines: [
                .progress(label: "Weekly limit", used: 100, limit: 100, format: .percent, resetsAt: resetsAt),
                .badge(label: "Pay as you go", text: "Disabled", colorHex: "#a3a3a3"),
            ],
            refreshedAt: now
        )
        XCTAssertEqual(ExhaustedPollingPolicy.blockingResetDate(in: grokPaygOff, descriptors: [grokWeekly], now: now), resetsAt)
    }

    func testStalenessThresholdHandlesResetGraceWindowFailingRefreshesAndRateLimitCarryOver() {
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let resetsAt = fetchedAt.addingTimeInterval(29 * 60)
        let weekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")

        let exhausted = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
            refreshedAt: fetchedAt
        )
        // Scheduled TTL at fetch time was 29m; threshold is 29m + 5m = 34m so opening at T+31m
        // (2m past reset, before the next 5m tick) does not flash a false Outdated tag.
        XCTAssertEqual(
            ExhaustedPollingPolicy.stalenessThreshold(for: exhausted, descriptors: [weekly]),
            34 * 60
        )

        // Active refresh error drops threshold straight back to 10m.
        XCTAssertEqual(
            ExhaustedPollingPolicy.stalenessThreshold(for: exhausted, descriptors: [weekly], hasActiveError: true),
            10 * 60
        )

        // Carried-over rate-limit warning also keeps the normal 10m threshold.
        let rateLimited = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
            refreshedAt: fetchedAt,
            warning: "Rate limited by Anthropic",
            warningAction: .wait
        )
        XCTAssertEqual(
            ExhaustedPollingPolicy.stalenessThreshold(for: rateLimited, descriptors: [weekly]),
            10 * 60
        )
    }

    func testLocalLimitsAPIUsesSlowPollExpiryForExhaustedSnapshots() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let resetsAt = fetchedAt.addingTimeInterval(4 * 86_400)
        let weekly = makeLimitDescriptor(id: "claude.weekly", label: "Weekly", limitKey: "weekly")
        let snapshot = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt)],
            refreshedAt: fetchedAt
        )
        // At T+15m, `/v1/limits` must report `stale: false` with `expiresAt == T+30m`.
        let midState = LocalUsageAPI.State(
            enabledOrderedIDs: ["claude"],
            knownIDs: ["claude"],
            snapshots: ["claude": snapshot],
            limitDescriptors: ["claude": [weekly]],
            errors: [:],
            generatedAt: fetchedAt.addingTimeInterval(15 * 60)
        )
        let midData = LocalLimitsAPI.encode(providerIDs: ["claude"], state: midState)
        let midJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: midData) as? [String: Any])
        let providers = try XCTUnwrap(midJSON["providers"] as? [String: Any])
        let claude = try XCTUnwrap(providers["claude"] as? [String: Any])
        XCTAssertEqual(claude["stale"] as? Bool, false)
        XCTAssertEqual(
            claude["expiresAt"] as? String,
            RunwayISO8601.string(from: fetchedAt.addingTimeInterval(30 * 60))
        )

        // At T+31m, `/v1/limits` reports `stale: true`.
        let expiredState = LocalUsageAPI.State(
            enabledOrderedIDs: ["claude"],
            knownIDs: ["claude"],
            snapshots: ["claude": snapshot],
            limitDescriptors: ["claude": [weekly]],
            errors: [:],
            generatedAt: fetchedAt.addingTimeInterval(31 * 60)
        )
        let expiredData = LocalLimitsAPI.encode(providerIDs: ["claude"], state: expiredState)
        let expiredJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: expiredData) as? [String: Any])
        let expiredProviders = try XCTUnwrap(expiredJSON["providers"] as? [String: Any])
        let expiredClaude = try XCTUnwrap(expiredProviders["claude"] as? [String: Any])
        XCTAssertEqual(expiredClaude["stale"] as? Bool, true)
    }
}
