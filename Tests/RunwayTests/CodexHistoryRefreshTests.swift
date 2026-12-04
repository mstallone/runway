import XCTest
@testable import Runway

@MainActor
final class CodexHistoryRefreshTests: XCTestCase {
    func testSlowScanDoesNotBlockOrRestartAndRetainedResultStartsFreshScanWithoutOverlap() async {
        let refresh = CodexHistoryRefresh<Int>()
        var continuations: [CheckedContinuation<Int, Never>] = []
        var starts = 0
        let operation: @MainActor () async -> Int = {
            starts += 1
            return await withCheckedContinuation { continuations.append($0) }
        }

        // First call times out; one scan is in flight.
        let first = await refresh.value(wait: .zero, operation: operation)
        XCTAssertNil(first)
        while continuations.isEmpty { await Task.yield() }

        // Second call while scan 1 is still running does not start a second scan.
        let second = await refresh.value(wait: .zero, operation: operation)
        XCTAssertNil(second)
        XCTAssertEqual(starts, 1)

        // Scan 1 finishes; third call collects 42 and starts scan 2 (still slow) without overlap.
        continuations[0].resume(returning: 42)
        while !refresh.hasCompletedResult { await Task.yield() }
        let collected = await refresh.value(wait: .zero, operation: operation)
        XCTAssertEqual(collected, 42)
        while continuations.count < 2 { await Task.yield() }
        XCTAssertEqual(starts, 2)

        // A quick repeat refresh while scan 2 is still running keeps returning 42 (never flips back to nil).
        let repeated = await refresh.value(wait: .zero, operation: operation)
        XCTAssertEqual(repeated, 42, "latest completed result must remain available while the follow-up scan runs")
        XCTAssertEqual(starts, 2)

        // Scan 2 finishes; next call gets fresh 44 when the follow-up scan lands within budget.
        continuations[1].resume(returning: 43)
        while !refresh.hasCompletedResult { await Task.yield() }
        let next = await refresh.value(wait: .seconds(1)) { 44 }
        XCTAssertEqual(next, 44, "when the fresh scan lands within budget, it supersedes the previous value")
    }

    func testCancelledWaitDoesNotDiscardInFlightScan() async {
        let refresh = CodexHistoryRefresh<Int>()
        var release: CheckedContinuation<Int, Never>?
        let waiter = Task {
            await refresh.value(wait: .seconds(30)) {
                await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil { await Task.yield() }
        waiter.cancel()
        let cancelled = await waiter.value
        XCTAssertNil(cancelled)

        // While scan 1 is still in flight, another caller must attach rather than start a duplicate.
        let whileInFlight = await refresh.value(wait: .zero) {
            XCTFail("Duplicate scan")
            return 0
        }
        XCTAssertNil(whileInFlight)

        // Once scan 1 completes, its result is retained for the next caller.
        release?.resume(returning: 9)
        while !refresh.hasCompletedResult { await Task.yield() }
        var followUp: CheckedContinuation<Int, Never>?
        let recovered = await refresh.value(wait: .zero) {
            await withCheckedContinuation { followUp = $0 }
        }
        XCTAssertEqual(recovered, 9)
        while followUp == nil { await Task.yield() }
        followUp?.resume(returning: 10)
    }

    func testCancelledWaitWithRetainedResultDoesNotStartDuplicateScan() async {
        let refresh = CodexHistoryRefresh<Int>()
        var continuations: [CheckedContinuation<Int, Never>] = []
        var starts = 0
        let operation: @MainActor () async -> Int = {
            starts += 1
            return await withCheckedContinuation { continuations.append($0) }
        }

        // Seed a completed result (10) from scan 1.
        _ = await refresh.value(wait: .zero, operation: operation)
        while continuations.isEmpty { await Task.yield() }
        continuations[0].resume(returning: 10)
        while !refresh.hasCompletedResult { await Task.yield() }

        // Waiter 2 starts scan 2, then gets cancelled before scan 2 finishes.
        let waiter2 = Task {
            await refresh.value(wait: .seconds(30), operation: operation)
        }
        while continuations.count < 2 { await Task.yield() }
        XCTAssertEqual(starts, 2)
        waiter2.cancel()
        let cancelled = await waiter2.value
        XCTAssertNil(cancelled)

        // Waiter 3 arrives while scan 2 is still in flight: must NOT start scan 3, and returns latest 10.
        let fallback = await refresh.value(wait: .zero, operation: operation)
        XCTAssertEqual(fallback, 10)
        XCTAssertEqual(starts, 2, "must not start a third scan while scan 2 is still running")

        continuations[1].resume(returning: 20)
        while !refresh.hasCompletedResult { await Task.yield() }
        let collected = await refresh.value(wait: .zero, operation: operation)
        XCTAssertEqual(collected, 20)
        while continuations.count < 3 { await Task.yield() }
        continuations[2].resume(returning: 30)
    }

    func testNilBudgetWaitsInFullForSlowScan() async {
        let refresh = CodexHistoryRefresh<Int>()
        var release: CheckedContinuation<Int, Never>?
        let waiter = Task {
            await refresh.value(wait: nil) {
                await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil { await Task.yield() }
        release?.resume(returning: 77)
        let value = await waiter.value
        XCTAssertEqual(value, 77)
    }

    func testPositiveBudgetReturnsWithoutWaitingForNonCooperativeScan() async {
        let refresh = CodexHistoryRefresh<Int>()
        var release: CheckedContinuation<Int, Never>?
        let clock = ContinuousClock()
        let start = clock.now
        let value = await refresh.value(wait: .milliseconds(20)) {
            await withCheckedContinuation { release = $0 }
        }
        XCTAssertNil(value)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))

        while release == nil { await Task.yield() }
        release?.resume(returning: 4)
        let completed = await refresh.value(wait: .seconds(1)) {
            XCTFail("Duplicate scan")
            return 0
        }
        XCTAssertEqual(completed, 4)
    }

    func testReleasingOwnerCancelsBackgroundWork() async {
        var refresh: CodexHistoryRefresh<Int>? = CodexHistoryRefresh()
        let started = expectation(description: "started")
        let cancelled = expectation(description: "cancelled")
        _ = await refresh?.value(wait: .zero) {
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.fulfill() }
            return 1
        }
        await fulfillment(of: [started], timeout: 1)
        refresh = nil
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testProviderCatalogAppliesFiveSecondWaitByDefaultAndNilWhenOverridden() throws {
        let suite = "RunwayTests.CodexCatalogWait.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let appCodex = try XCTUnwrap(ProviderCatalog.make(defaults: defaults).compactMap { $0 as? CodexProvider }.first)
        XCTAssertEqual(appCodex.localHistoryWait, .seconds(5))

        let cliCodex = try XCTUnwrap(
            ProviderCatalog.make(defaults: defaults, codexLocalHistoryWait: nil).compactMap { $0 as? CodexProvider }.first
        )
        XCTAssertNil(cliCodex.localHistoryWait)

        let card = CodexAccountCard(
            id: "codex@work",
            displayName: "Codex Work",
            credentialHomePath: "/tmp/codex-work",
            logRoots: [URL(fileURLWithPath: "/tmp/codex-work")],
            receivesPiUsage: false
        )
        let appCard = try XCTUnwrap(
            ProviderCatalog.make(defaults: defaults, codexCards: [card]).compactMap { $0 as? CodexProvider }.first
        )
        XCTAssertEqual(appCard.localHistoryWait, .seconds(5))

        let cliCard = try XCTUnwrap(
            ProviderCatalog.make(defaults: defaults, codexCards: [card], codexLocalHistoryWait: nil)
                .compactMap { $0 as? CodexProvider }.first
        )
        XCTAssertNil(cliCard.localHistoryWait)
    }

    func testAuthWarningPreservesConnectPromptAndLoginRequiredWhileHistoryPending() async throws {
        let gate = PricingGate()
        let provider = CodexProvider(
            localHistoryWait: .zero,
            logUsageScanner: CodexLogFixture.scanner(home: nil),
            openCodeUsageScanner: CodexLogFixture.inactiveOpenCodeScanner(),
            pricing: { await gate.value() },
            piUsageCardID: nil
        )

        let snapshot = await provider.localUsageSnapshot(
            mapped: CodexMappedUsage(plan: nil, lines: []),
            warning: "Codex login found in Keychain",
            warningIsConnectPrompt: true
        )
        XCTAssertEqual(snapshot.warning, "Codex login found in Keychain")
        XCTAssertEqual(snapshot.warningIsConnectPrompt, true)
        XCTAssertNil(snapshot.warningReplacesEmptyRows)
        XCTAssertEqual(snapshot.loginRequired, true)
        XCTAssertTrue(snapshot.lines.isEmpty, "pending history must not emit a premature No usage data badge")

        let defaults = try XCTUnwrap(UserDefaults(testSuiteName: "codex-auth-pending-\(UUID().uuidString)"))
        let stub = TestProviderRuntime(
            provider: provider.provider,
            descriptors: provider.widgetDescriptors,
            snapshot: snapshot
        )
        let store = WidgetDataStore(
            registry: WidgetRegistry.from([stub]),
            providers: [stub],
            defaults: defaults
        )
        _ = await store.refresh(providerID: provider.provider.id, force: true)
        XCTAssertEqual(
            store.usageUnavailableMessage(for: provider.provider.id, placedDescriptors: provider.widgetDescriptors),
            "Codex login found in Keychain",
            "auth warning combined with pending history must still replace empty rows"
        )

        await gate.release()
    }

    func testPendingHistoryPublishesLiveQuotaWithoutLoginRequiredOrNoDataBadge() async throws {
        let gate = PricingGate()
        let now = RunwayISO8601.date(from: "2026-02-20T14:30:00Z")!
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-retained.jsonl": [
                CodexLogFixture.turnContext(timestamp: "2026-02-20T14:00:00Z", model: "gpt-5.2"),
                CodexLogFixture.tokenCount(
                    timestamp: "2026-02-20T14:01:00Z",
                    last: CodexLogFixture.usage(input: 100, output: 50)
                )
            ].joined(separator: "\n")
        ])
        defer { try? FileManager.default.removeItem(at: home) }

        let provider = CodexProvider(
            localHistoryWait: .zero,
            logUsageScanner: CodexLogFixture.scanner(home: home),
            openCodeUsageScanner: CodexLogFixture.inactiveOpenCodeScanner(),
            now: { now },
            pricing: { await gate.value() },
            piUsageCardID: nil
        )

        let pendingEmpty = await provider.localUsageSnapshot(
            mapped: CodexMappedUsage(plan: nil, lines: []),
            warning: nil
        )
        XCTAssertEqual(pendingEmpty.warning, "Local token history is still updating.")
        XCTAssertEqual(pendingEmpty.resolvedWarningAction, .refresh)
        XCTAssertEqual(pendingEmpty.loginRequired, false)
        XCTAssertNil(pendingEmpty.usageHistory)
        XCTAssertTrue(pendingEmpty.lines.isEmpty, "pending history must not emit a premature No usage data badge")

        let pendingQuota = await provider.localUsageSnapshot(
            mapped: CodexMappedUsage(plan: "Pro", lines: [.progress(label: "Weekly", used: 58, limit: 100, format: .percent)]),
            warning: nil
        )
        XCTAssertEqual(pendingQuota.loginRequired, false)
        XCTAssertNotNil(pendingQuota.line(label: "Weekly"))
        XCTAssertNil(pendingQuota.usageHistory)

        await gate.release()
        var completed = pendingQuota
        for _ in 0..<100 {
            completed = await provider.localUsageSnapshot(
                mapped: CodexMappedUsage(plan: "Pro", lines: [.progress(label: "Weekly", used: 19, limit: 100, format: .percent)]),
                warning: nil
            )
            if completed.usageHistory != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(completed.usageHistory)
        XCTAssertNotNil(completed.line(label: "Today"))
        XCTAssertNil(completed.warning)
        XCTAssertEqual(completed.loginRequired, false)
    }

    func testPendingCodexSnapshotPreservesLastGoodSpendAndUnlocksResetRemindersInStore() async throws {
        let now = RunwayISO8601.date(from: "2026-06-18T12:00:00Z")!
        let expiry = now.addingTimeInterval(3 * 24 * 3600)
        let suite = "RunwayTests.CodexPendingStore.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let gate = PricingGate()
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-store.jsonl": [
                CodexLogFixture.turnContext(timestamp: "2026-06-18T10:00:00Z", model: "gpt-5.2"),
                CodexLogFixture.tokenCount(
                    timestamp: "2026-06-18T10:01:00Z",
                    last: CodexLogFixture.usage(input: 1000, output: 500)
                )
            ].joined(separator: "\n")
        ])
        defer { try? FileManager.default.removeItem(at: home) }

        let failUsage = FailureSwitch()
        let codex = CodexProvider(
            localHistoryWait: .zero,
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": "/tmp/codex-pending-store"]),
                files: FakeFiles(["/tmp/codex-pending-store/auth.json": #"{"tokens":{"access_token":"token"}}"#]),
                keychain: FakeKeychain(),
                now: { now }
            ),
            usageClient: CodexUsageClient(http: RoutingHTTPClient { request in
                if request.url == CodexUsageClient.resetCreditsURL {
                    let iso = RunwayISO8601.string(from: expiry)
                    return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"available_count":1,"credits":[{"status":"available","expires_at":"\#(iso)"}]}"#.utf8))
                }
                if await failUsage.isEnabled {
                    return HTTPResponse(statusCode: 500, headers: [:], body: Data())
                }
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"rate_limit":{"secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":3600}}}"#.utf8)
                )
            }),
            logUsageScanner: CodexLogFixture.scanner(home: home),
            openCodeUsageScanner: CodexLogFixture.inactiveOpenCodeScanner(),
            now: { now },
            pricing: { await gate.value() },
            piUsageCardID: nil
        )

        // Seed a last-good snapshot with spend history before the slow refresh runs.
        let seededDay = DailyUsageEntry(date: DailyUsageAccumulator.dayKey(from: now), totalTokens: 5000, costUSD: 2.5)
        let seededHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [seededDay]))
        let seededSnapshot = ProviderSnapshot.make(
            provider: codex.provider,
            plan: "Pro",
            lines: [.values(label: "Today", values: [MetricValue(number: 2.5, kind: .dollars, estimated: true)])],
            refreshedAt: now.addingTimeInterval(-600),
            usageHistory: seededHistory
        )
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 3600, now: { now })
        cache.store(seededSnapshot, producedByIdentityKey: codex.snapshotAccountIdentityKey)

        let registry = WidgetRegistry.from([codex])
        let store = WidgetDataStore(
            registry: registry,
            providers: [codex],
            cache: cache,
            defaults: defaults,
            now: { now }
        )
        XCTAssertNotNil(store.snapshots["codex"], "seeded last-good snapshot should load from cache")

        // Force refresh hits the gated scan -> publishes live Weekly + resets + pending notice,
        // preserves last-good Today spend, unlocks reset-credit reminders (`canNotify == true`),
        // and does not replace an empty bounded row (Session) with a failure-style card notice.
        let outcome = await store.refresh(providerID: "codex", force: true)
        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(store.snapshots["codex"]?.warning, "Local token history is still updating.")
        XCTAssertNotNil(store.snapshots["codex"]?.line(label: "Weekly"))
        XCTAssertNotNil(store.snapshots["codex"]?.line(label: "Today"), "last-good spend history must be preserved while pending")
        let sessionDescriptor = try XCTUnwrap(codex.widgetDescriptors.first { $0.id == "codex.session" })
        XCTAssertFalse(store.data(for: sessionDescriptor).hasData, "Session bar has no data in this fixture")
        XCTAssertNil(
            store.usageUnavailableMessage(for: "codex", placedDescriptors: codex.widgetDescriptors),
            "informational pending-history notice must not replace empty bounded rows with a failure notice"
        )
        let reminderMetrics = store.resetExpiryNotificationMetrics()
        XCTAssertEqual(reminderMetrics.count, 1)
        XCTAssertEqual(reminderMetrics.first?.canNotify, true, "pending-history notice must not block reset reminders")

        // A subsequent hard refresh failure must still replace empty bounded rows even though the
        // retained last-good snapshot carried `warningReplacesEmptyRows == false`.
        await failUsage.enable()
        _ = await store.refresh(providerID: "codex", force: true)
        XCTAssertNotNil(store.errorMessage(for: "codex"))
        XCTAssertEqual(
            store.usageUnavailableMessage(for: "codex", placedDescriptors: codex.widgetDescriptors),
            store.errorMessage(for: "codex"),
            "a hard refresh error must override warningReplacesEmptyRows == false"
        )

        await gate.release()
    }

    func testCompletedEmptyHistoryStillShowsNoUsageDataBadge() async {
        let provider = CodexProvider(
            localHistoryWait: .seconds(1),
            logUsageScanner: CodexLogFixture.scanner(home: nil),
            openCodeUsageScanner: CodexLogFixture.inactiveOpenCodeScanner(),
            pricing: {
                ModelPricing(
                    supplement: PricingSupplement(),
                    primary: PricingCatalog(entries: [:]),
                    secondary: PricingCatalog(entries: [:])
                )
            },
            piUsageCardID: nil
        )
        let snapshot = await provider.localUsageSnapshot(
            mapped: CodexMappedUsage(plan: nil, lines: []),
            warning: nil
        )
        XCTAssertNil(snapshot.warning)
        XCTAssertTrue(snapshot.lines.contains { line in
            if case .badge(_, let text, _, _) = line { return text == "No usage data" }
            return false
        })
    }
}

private actor PricingGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func value() async -> ModelPricing {
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
        return ModelPricing(
            supplement: PricingSupplement(),
            primary: PricingCatalog(entries: [
                "gpt-5.2": ModelRates(
                    inputPerMillion: 1, outputPerMillion: 3,
                    cacheWritePerMillion: 1, cacheReadPerMillion: 0.1
                )
            ]),
            secondary: PricingCatalog(entries: [:])
        )
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor FailureSwitch {
    private(set) var isEnabled = false
    func enable() { isEnabled = true }
}
