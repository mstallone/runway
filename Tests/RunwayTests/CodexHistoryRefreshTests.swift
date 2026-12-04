import XCTest
@testable import Runway

@MainActor
final class CodexHistoryRefreshTests: XCTestCase {
    func testSlowScanDoesNotBlockOrRestartAndCompletedResultIsCollected() async {
        let refresh = CodexHistoryRefresh<Int>()
        var continuation: CheckedContinuation<Int, Never>?
        var starts = 0
        let operation: @MainActor () async -> Int = {
            starts += 1
            return await withCheckedContinuation { continuation = $0 }
        }

        let first = await refresh.value(wait: .zero, operation: operation)
        XCTAssertNil(first)
        while continuation == nil { await Task.yield() }

        let second = await refresh.value(wait: .zero, operation: operation)
        XCTAssertNil(second)
        XCTAssertEqual(starts, 1)

        continuation?.resume(returning: 42)
        let completed = await refresh.value(wait: .seconds(1), operation: operation)
        XCTAssertEqual(completed, 42)
        XCTAssertEqual(starts, 1)

        let next = await refresh.value(wait: .seconds(1)) { 43 }
        XCTAssertEqual(next, 43)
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

        release?.resume(returning: 9)
        let recovered = await refresh.value(wait: .seconds(1)) {
            XCTFail("Duplicate scan")
            return 0
        }
        XCTAssertEqual(recovered, 9)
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

    func testAuthWarningPreservesConnectPromptAndLoginRequiredWhileHistoryPending() async {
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
        XCTAssertEqual(snapshot.loginRequired, true)
        XCTAssertTrue(snapshot.lines.isEmpty, "pending history must not emit a premature No usage data badge")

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
        let starts = await gate.starts
        XCTAssertEqual(starts, 1)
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
    private(set) var starts = 0

    func value() async -> ModelPricing {
        starts += 1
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
