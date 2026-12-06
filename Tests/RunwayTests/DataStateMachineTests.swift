import Security
import XCTest
import os
@testable import Runway

@MainActor
final class DataStateMachineTests: XCTestCase {
    private func makeLocalDefaults(_ suffix: String) -> UserDefaults {
        let suite = "runway.tests.datastatemachine.\(suffix).\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    // MARK: - ICloudUsageSyncStore (#1, #4)

    func testICloudReenableCancelsPendingOptOutRetryAndDoesNotDeleteActiveRecord() async throws {
        let defaults = makeDefaults("reenable-cancels-optout", syncEnabled: true)
        let cloudStore = ToggleableUsageCloudStore()
        await cloudStore.setDeleteFails(true)

        let sync = ICloudUsageSyncStore(
            dataStore: makeDataStore(defaults),
            defaults: defaults,
            cloudStore: cloudStore,
            deviceIDStore: MemoryDeviceIDStore(),
            writeDebounce: .milliseconds(10),
            pollInterval: nil,
            optOutRetryDelays: [.milliseconds(40)]
        )
        let initialWrote = await waitUntil { await cloudStore.writeCount >= 1 }
        XCTAssertTrue(initialWrote)

        // Opt out while deletes fail -> pending opt-out retry loop starts.
        sync.enabled = false
        let optOutPending = await waitUntil {
            defaults.bool(forKey: "runway.icloudSync.pendingOptOutDeletion.v1")
        }
        XCTAssertTrue(optOutPending)

        // Re-enable sync before allowing deletes again so no race window exists between enabling
        // deletes and flipping `enabled` back to `true`.
        let writesBeforeReenable = await cloudStore.writeCount
        sync.enabled = true
        await cloudStore.setDeleteFails(false)
        let reenabledWrote = await waitUntil { await cloudStore.writeCount > writesBeforeReenable }
        XCTAssertTrue(reenabledWrote)

        try await Task.sleep(for: .milliseconds(150))

        XCTAssertFalse(defaults.bool(forKey: "runway.icloudSync.pendingOptOutDeletion.v1"))
        let successfulDeletes = await cloudStore.successfulDeletes
        XCTAssertEqual(successfulDeletes, 0, "re-enabling sync must cancel pending opt-out deletion retries")
        XCTAssertNil(sync.serviceError)
    }

    func testICloudNonProvisionalIdentityErrorClearsWhenStorageRecovers() async throws {
        let defaults = makeDefaults("identity-error-recovers", syncEnabled: true)
        let existingID = UUID().uuidString.lowercased()
        defaults.set(existingID, forKey: "runway.icloudSync.deviceID.v1")

        let idStore = FlakyDeviceIDStore(shouldFail: true)
        let cloudStore = ToggleableUsageCloudStore()
        let sync = ICloudUsageSyncStore(
            dataStore: makeDataStore(defaults),
            defaults: defaults,
            cloudStore: cloudStore,
            deviceIDStore: idStore,
            writeDebounce: .milliseconds(10),
            pollInterval: .milliseconds(30),
            optOutRetryDelays: []
        )
        XCTAssertNotNil(sync.serviceError, "transient write failure at init sets non-provisional identityError")

        // Storage recovers; the poll cadence retries identity persistence and clears the error.
        idStore.shouldFail = false
        let cleared = await waitUntil { sync.serviceError == nil }
        XCTAssertTrue(cleared, "non-provisional identityError should clear once device-ID storage recovers")
    }

    func testICloudDisableIgnoresLateReadError() async throws {
        let defaults = makeDefaults("disable-ignores-late-read", syncEnabled: true)
        let cloudStore = ToggleableUsageCloudStore()
        await cloudStore.holdNextLoad(shouldThrow: true)

        let sync = ICloudUsageSyncStore(
            dataStore: makeDataStore(defaults),
            defaults: defaults,
            cloudStore: cloudStore,
            deviceIDStore: MemoryDeviceIDStore(),
            writeDebounce: .milliseconds(10),
            pollInterval: nil,
            optOutRetryDelays: []
        )
        let loadStarted = await waitUntil { await cloudStore.loadInFlight }
        XCTAssertTrue(loadStarted)

        sync.enabled = false
        let deleted = await waitUntil { await cloudStore.successfulDeletes >= 1 }
        XCTAssertTrue(deleted)

        await cloudStore.releaseLoad()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(sync.serviceError)
    }

    // MARK: - Keychain quiet-read contention (#2)

    func testQuietReadUIContentionDoesNotTripKeychainBreaker() {
        let coordinator = KeychainReadCoordinator(revalidateAfter: 900)
        let state = OSAllocatedUnfairLock(initialState: (secretCalls: 0, allowSwitch: false))
        let secretData = Data("secret-token".utf8)
        let accessor = SecurityKeychainAccessor(
            coordinator: coordinator,
            copyMatching: { query, result in
                let dict = query as NSDictionary
                if dict[kSecReturnAttributes as String] as? Bool == true {
                    result?.pointee = [kSecAttrModificationDate as String: Date(timeIntervalSince1970: 100)] as CFDictionary
                    return errSecSuccess
                }
                if dict[kSecReturnData as String] as? Bool == true {
                    state.withLock { $0.secretCalls += 1 }
                    result?.pointee = secretData as CFData
                    return errSecSuccess
                }
                return errSecSuccess
            },
            setUserInteractionAllowed: { _ in
                state.withLock { $0.allowSwitch } ? errSecSuccess : errSecNotAvailable
            }
        )

        // Cycle 1: quiet window cannot be entered (simulated contention / switch failure).
        let first = accessor.readGenericPasswordWithoutUserInteraction(service: "test-svc", account: "acct")
        XCTAssertEqual(first, .unavailable)
        XCTAssertNil(coordinator.lastFailureCategory(service: "test-svc", account: "acct"), "contention must not trip the breaker")

        // Cycle 2: quiet window is available again — must retry immediately instead of hitting a 15m breaker.
        state.withLock { $0.allowSwitch = true }
        let second = accessor.readGenericPasswordWithoutUserInteraction(service: "test-svc", account: "acct")
        XCTAssertEqual(second, .value("secret-token"))
        XCTAssertEqual(state.withLock { $0.secretCalls }, 1)
    }

    func testClaudeDesktopQuietReadContentionDoesNotTripBreaker() throws {
        let coordinator = KeychainReadCoordinator(revalidateAfter: 900)
        let allowSwitch = OSAllocatedUnfairLock(initialState: false)
        let reader = ClaudeDesktopSafeStorageKeyReader(
            coordinator: coordinator,
            copyMatching: { query, result in
                let dict = query as NSDictionary
                if dict[kSecReturnData as String] as? Bool == true {
                    result?.pointee = Data("desktop-key".utf8) as CFData
                    return errSecSuccess
                }
                return errSecSuccess
            },
            setUserInteractionAllowed: { _ in
                allowSwitch.withLock { $0 } ? errSecSuccess : errSecNotAvailable
            }
        )

        XCTAssertThrowsError(try reader.readPassword(allowInteraction: false))
        XCTAssertNil(
            coordinator.lastFailureCategory(service: "Claude Safe Storage", account: "Claude"),
            "contention must not trip the 15m breaker"
        )

        allowSwitch.withLock { $0 = true }
        let password = try reader.readPassword(allowInteraction: false)
        XCTAssertEqual(password, "desktop-key")
    }

    // MARK: - QuotaNotificationEvaluator (#3)

    func testQuotaNotificationFailedDeliveryOnNewWindowRetainsResetBaseline() async {
        let evaluator = QuotaNotificationEvaluator()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let window1Reset = base.addingTimeInterval(3600)
        let window2Reset = base.addingTimeInterval(7200)
        let toggles = PaceNotificationToggles(
            underTenPercent: true,
            healthyToClose: true,
            closeToRunningOut: true
        )

        func makeMetric(used: Double, resetsAt: Date) -> QuotaNotificationEvaluator.Metric {
            let data = WidgetData(
                title: "Weekly",
                icon: .providerMark("claude"),
                kind: .percent,
                used: used,
                limit: 100,
                displayMode: .remaining,
                resetsAt: resetsAt,
                periodDurationMs: 3600 * 1000
            )
            return QuotaNotificationEvaluator.Metric(key: "claude.weekly", providerID: "claude", data: data)
        }

        // Prime in Window 1 at 50%, then trigger running-out + under-10% (95% used).
        await evaluator.evaluate(
            metrics: [makeMetric(used: 50, resetsAt: window1Reset)],
            toggles: toggles,
            now: base.addingTimeInterval(1800),
            providerName: { _ in "Claude" },
            post: { _, _, _, _ in true }
        )
        var deliveredInWindow1: [String] = []
        await evaluator.evaluate(
            metrics: [makeMetric(used: 95, resetsAt: window1Reset)],
            toggles: toggles,
            now: base.addingTimeInterval(1900),
            providerName: { _ in "Claude" },
            post: { id, _, _, _ in deliveredInWindow1.append(id); return true }
        )
        XCTAssertFalse(deliveredInWindow1.isEmpty)

        // Window 2 begins after window1Reset; first evaluation is already at 95% used, but delivery fails.
        await evaluator.evaluate(
            metrics: [makeMetric(used: 95, resetsAt: window2Reset)],
            toggles: toggles,
            now: window1Reset.addingTimeInterval(1200),
            providerName: { _ in "Claude" },
            post: { _, _, _, _ in false }
        )

        // Next pass in Window 2 with delivery restored must still fire (old Window 1 state must not silence it).
        var deliveredInWindow2: [String] = []
        await evaluator.evaluate(
            metrics: [makeMetric(used: 95, resetsAt: window2Reset)],
            toggles: toggles,
            now: window1Reset.addingTimeInterval(1260),
            providerName: { _ in "Claude" },
            post: { id, _, _, _ in deliveredInWindow2.append(id); return true }
        )
        XCTAssertTrue(
            deliveredInWindow2.contains("claude.closeToRunningOut") || deliveredInWindow2.contains("claude.healthyToClose"),
            "failed pace delivery on a new reset window must retry on the next pass (got \(deliveredInWindow2))"
        )
        XCTAssertTrue(
            deliveredInWindow2.contains("claude.underTenPercent"),
            "failed under-10% delivery on a new reset window must retry on the next pass (got \(deliveredInWindow2))"
        )
    }

    // MARK: - WidgetDataStore cache hit vs active error (#5)

    func testWidgetDataStoreBypassesCacheHitWhenProviderHasActiveError() async {
        let defaults = makeLocalDefaults("error-bypasses-cache")
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor(
            id: "claude.session",
            providerID: "claude",
            metricLabel: "Session",
            sample: WidgetData(title: "Session", icon: provider.icon, kind: .percent, used: 0, limit: 100, displayMode: .remaining)
        )
        let runtime = ScriptedProviderRuntime(
            provider: provider,
            descriptors: [descriptor],
            responses: [
                ProviderSnapshot(providerID: "claude", displayName: "Claude", lines: [
                    .progress(label: "Session", used: 20, limit: 100, format: .percent)
                ]),
                ProviderSnapshot.error(provider: provider, message: "Temporary error"),
                ProviderSnapshot(providerID: "claude", displayName: "Claude", lines: [
                    .progress(label: "Session", used: 30, limit: 100, format: .percent)
                ]),
            ]
        )
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"),
            defaults: defaults
        )

        let first = await store.refresh(providerID: "claude", force: true)
        XCTAssertEqual(first, .refreshed)
        XCTAssertNil(store.providerErrors["claude"])

        // Forced refresh fails while the T=0 snapshot is still TTL-fresh in cache.
        let second = await store.refresh(providerID: "claude", force: true)
        XCTAssertEqual(second, .failed)
        XCTAssertNotNil(store.providerErrors["claude"])

        // Clearing failure backoff (e.g. toggle off/on) + non-forced refresh must retry instead of
        // returning `.cacheHit` with a stuck error.
        store.clearFailureBackoff(for: "claude")
        let third = await store.refresh(providerID: "claude", force: false)
        XCTAssertEqual(third, .refreshed)
        XCTAssertNil(store.providerErrors["claude"])
    }

    // MARK: - ProviderAccountsStore anchor swap (#6)

    func testReconcileStripsSwappedAnchorSoResolvedDisplayNameReturnsNewAccount() throws {
        let defaults = makeLocalDefaults("anchor-swap")
        let store = ProviderAccountsStore(defaults: defaults)

        let firstRecords = store.reconcile(with: [
            ProviderAccountsStore.AccountObservation(
                family: "claude",
                identityKey: "acct-a",
                label: "a@example.com",
                sources: [ProviderAccountSource(kind: .defaultHome, anchor: "/Users/dev/.claude", holdsDefaultSource: true)]
            )
        ])
        store.rename(cardID: firstRecords[0].id, to: "Old Work")

        // User signs out of Account A in /Users/dev/.claude and signs into Account B in the same directory.
        let secondRecords = store.reconcile(with: [
            ProviderAccountsStore.AccountObservation(
                family: "claude",
                identityKey: "acct-b",
                label: "b@example.com",
                sources: [ProviderAccountSource(kind: .defaultHome, anchor: "/Users/dev/.claude", holdsDefaultSource: true)]
            )
        ])
        let accountB = try XCTUnwrap(secondRecords.first { $0.identityKey == "acct-b" })
        store.rename(cardID: accountB.id, to: "New Personal")

        XCTAssertEqual(
            store.resolvedDisplayName(anchoredAt: "/Users/dev/.claude", family: "claude"),
            "New Personal",
            "swapped-out sibling must not keep claiming the directory anchor"
        )
    }

    // MARK: - ResetExpiryNotificationEvaluator corrupt storage (#8)

    func testCorruptResetExpiryHistoryIsClearedForNextLaunchAndOnDisable() async {
        let defaults = makeLocalDefaults("corrupt-reset-history")
        defaults.set(Data("not-json".utf8), forKey: "runway.notifications.resetExpiryHistory.v1")

        let evaluator = ResetExpiryNotificationEvaluator(defaults: defaults)
        XCTAssertNotNil(evaluator.errorMessage)
        XCTAssertNil(
            defaults.data(forKey: "runway.notifications.resetExpiryHistory.v1"),
            "corrupt history blob should be removed so a relaunch does not stay permanently errored"
        )

        // Disabling reminders clears the stale storage notice.
        await evaluator.evaluate(
            metrics: [],
            enabled: false,
            now: Date(),
            post: { _ in true },
            remove: { _ in }
        )
        XCTAssertNil(evaluator.errorMessage)
    }
}

// MARK: - Test Doubles

private actor ToggleableUsageCloudStore: UsageCloudStoring {
    private(set) var writeCount = 0
    private(set) var successfulDeletes = 0
    private(set) var loadInFlight = false
    private var deleteFails = false
    private var holdLoad = false
    private var loadShouldThrow = false
    private var loadContinuation: CheckedContinuation<Void, Never>?

    func setDeleteFails(_ fails: Bool) { deleteFails = fails }

    func holdNextLoad(shouldThrow: Bool) {
        holdLoad = true
        loadShouldThrow = shouldThrow
    }

    func releaseLoad() {
        holdLoad = false
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func loadDocuments() async throws -> UsageHistoryLoadResult {
        if holdLoad {
            loadInFlight = true
            await withCheckedContinuation { cont in
                loadContinuation = cont
            }
            loadInFlight = false
            if loadShouldThrow {
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulated load failure"])
            }
        }
        return UsageHistoryLoadResult(documents: [], invalidRecordMessages: [])
    }

    func write(_ record: DeviceSyncRecord) async throws {
        writeCount += 1
    }

    func delete(deviceID: String) async throws {
        if deleteFails {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "simulated delete failure"])
        }
        successfulDeletes += 1
    }
}

private final class FlakyDeviceIDStore: ICloudDeviceIDStoring, @unchecked Sendable {
    var shouldFail: Bool
    private var stored: String?

    init(shouldFail: Bool) {
        self.shouldFail = shouldFail
    }

    func readDeviceID() throws -> String? {
        if shouldFail {
            throw NSError(domain: "test", code: 3, userInfo: [NSLocalizedDescriptionKey: "storage unavailable"])
        }
        return stored
    }

    func writeDeviceID(_ deviceID: String) throws {
        if shouldFail {
            throw NSError(domain: "test", code: 4, userInfo: [NSLocalizedDescriptionKey: "storage unavailable"])
        }
        stored = deviceID
    }

    func migrateLegacyDeviceID(allowInteraction: Bool) throws -> String? { nil }
}

@MainActor
private final class ScriptedProviderRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    private var responses: [ProviderSnapshot]

    init(provider: Provider, descriptors: [WidgetDescriptor], responses: [ProviderSnapshot]) {
        self.provider = provider
        self.widgetDescriptors = descriptors
        self.responses = responses
    }

    func refresh() async -> ProviderSnapshot {
        responses.removeFirst()
    }
}
