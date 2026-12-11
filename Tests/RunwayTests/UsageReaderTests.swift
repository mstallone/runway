import XCTest
@testable import Runway

@MainActor
final class UsageReaderTests: XCTestCase {
    private final class StubProvider: ProviderRuntime {
        let provider: Provider
        var widgetDescriptors: [WidgetDescriptor] {
            [WidgetDescriptor.percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent")]
        }
        var refreshCount = 0
        var refreshError: String?
        var refreshedAt = Date()
        var usedPercent: Double = 20
        var warningAction: ProviderSnapshot.WarningAction?
        var localCredentials = true

        init(id: String = "stub", displayName: String? = nil, hasLocalCredentials: Bool = true) {
            self.provider = Provider(id: id, displayName: displayName ?? id.capitalized, icon: .providerMark(id))
            self.localCredentials = hasLocalCredentials
        }

        func hasLocalCredentials() async -> Bool { localCredentials }

        func refresh() async -> ProviderSnapshot {
            refreshCount += 1
            if let refreshError {
                return .error(provider: provider, message: refreshError)
            }
            return ProviderSnapshot(
                providerID: provider.id,
                displayName: provider.displayName,
                lines: [.progress(label: "Weekly", used: usedPercent, limit: 100, format: .percent)],
                refreshedAt: refreshedAt,
                warning: warningAction == .wait ? "Blocked. Be patient." : nil,
                warningAction: warningAction
            )
        }
    }

    private func defaults() -> UserDefaults {
        let suite = "UsageReaderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testReadsSharedSnapshotCacheWithoutRefreshing() async throws {
        let defaults = defaults()
        let provider = StubProvider()
        ProviderSnapshotCache(userDefaults: defaults).store(await provider.refresh())
        provider.refreshCount = 0

        let result = try await UsageReader(userDefaults: defaults, providers: [provider]).read(providerID: "stub")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])

        XCTAssertNotNil((object["providers"] as? [String: Any])?["stub"])
        XCTAssertEqual(provider.refreshCount, 0)
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testRepeatedReadsUnderAWaitNoticeAskTheProviderOnce() async throws {
        // Each `runway` run is a new process with no in-memory cooldown. Limits carried through a
        // rate limit keep their real, old `refreshedAt`; that must not make every run ask again.
        let defaults = defaults()
        let provider = StubProvider()
        provider.refreshedAt = Date().addingTimeInterval(-3 * 86_400)
        provider.warningAction = .wait

        for _ in 0..<3 {
            let result = try await UsageReader(userDefaults: defaults, providers: [provider]).read(providerID: "stub")
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
            XCTAssertNotNil((object["providers"] as? [String: Any])?["stub"])
        }
        XCTAssertEqual(provider.refreshCount, 1)

        // Without the wait notice an old-dated snapshot is stale by its own time, as before.
        let ordinary = StubProvider(id: "plain")
        ordinary.refreshedAt = Date().addingTimeInterval(-3 * 86_400)
        let plainDefaults = self.defaults()
        for _ in 0..<3 {
            _ = try await UsageReader(userDefaults: plainDefaults, providers: [ordinary]).read(providerID: "plain")
        }
        XCTAssertEqual(ordinary.refreshCount, 3)
    }

    func testForceUsesSharedProviderAndStoresResult() async throws {
        let defaults = defaults()
        let provider = StubProvider()
        let reader = UsageReader(userDefaults: defaults, providers: [provider])

        let result = try await reader.read(providerID: "stub", force: true)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
        let cached = ProviderSnapshotCache(userDefaults: defaults).loadSnapshots(providerIDs: ["stub"])

        XCTAssertEqual(provider.refreshCount, 1)
        XCTAssertNotNil((object["providers"] as? [String: Any])?["stub"])
        XCTAssertEqual(cached["stub"]?.line(label: "Weekly"), .progress(
            label: "Weekly",
            used: 20,
            limit: 100,
            format: .percent,
            resetsAt: nil,
            periodDurationMs: nil,
            colorHex: nil
        ))
    }

    func testStalePersistedSnapshotRefreshesBeforeReading() async throws {
        let defaults = defaults()
        let provider = StubProvider()
        provider.refreshedAt = Date().addingTimeInterval(-RefreshSetting.interval - 1)
        ProviderSnapshotCache(userDefaults: defaults).store(await provider.refresh())
        provider.refreshCount = 0
        provider.refreshedAt = Date()

        let result = try await UsageReader(userDefaults: defaults, providers: [provider]).read(providerID: "stub")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])

        XCTAssertNotNil((object["providers"] as? [String: Any])?["stub"])
        XCTAssertEqual(provider.refreshCount, 1)
    }

    func testForcedProviderReadRefreshesOnlyRequestedProvider() async throws {
        let defaults = defaults()
        let requested = StubProvider(id: "requested")
        let other = StubProvider(id: "other")

        _ = try await UsageReader(userDefaults: defaults, providers: [requested, other])
            .read(providerID: "requested", force: true)

        XCTAssertEqual(requested.refreshCount, 1)
        XCTAssertEqual(other.refreshCount, 0)
    }

    func testUnknownProviderFailsBeforeRefresh() async {
        let defaults = defaults()
        let provider = StubProvider()

        do {
            _ = try await UsageReader(userDefaults: defaults, providers: [provider]).read(providerID: "missing", force: true)
            XCTFail("Expected unknown provider error")
        } catch UsageReaderError.unknownProvider(let providerID) {
            XCTAssertEqual(providerID, "missing")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(provider.refreshCount, 0)
    }

    func testFailedForceWithoutCacheReturnsMachineReadableError() async throws {
        let defaults = defaults()
        let provider = StubProvider()
        provider.refreshError = "Not logged in"

        let result = try await UsageReader(userDefaults: defaults, providers: [provider])
            .read(providerID: "stub", force: true)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
        let errors = try XCTUnwrap(root["errors"] as? [[String: Any]])

        XCTAssertEqual(result.warnings, ["stub: Not logged in"])
        XCTAssertEqual(errors.first?["providerId"] as? String, "stub")
        XCTAssertEqual(errors.first?["message"] as? String, "Not logged in")
    }

    func testUnseededBareReadOnlyRefreshesLocallyDetectedProvidersWithoutMutatingDefaults() async throws {
        let defaults = defaults()
        let detected = StubProvider(id: "detected", hasLocalCredentials: true)
        let absent = StubProvider(id: "absent", hasLocalCredentials: false)

        let result = try await UsageReader(userDefaults: defaults, providers: [detected, absent]).read()
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
        let providers = try XCTUnwrap(root["providers"] as? [String: Any])

        XCTAssertNotNil(providers["detected"])
        XCTAssertNil(providers["absent"])
        XCTAssertEqual(detected.refreshCount, 1)
        XCTAssertEqual(absent.refreshCount, 0)
        // Fresh-install detection in the CLI must stay read-only so the app's own first-run seed still runs.
        XCTAssertNil(defaults.stringArray(forKey: "runway.enabledProviders.v1"))
        XCTAssertNil(defaults.stringArray(forKey: "runway.knownProviders.v1"))
    }

    func testReadDashboardBuildsReadOnlySessionWithLiveModeToggles() async throws {
        let defaults = defaults()
        let provider = StubProvider(id: "stub")
        ProviderSnapshotCache(userDefaults: defaults).store(await provider.refresh())
        provider.refreshCount = 0

        let session = try await UsageReader(userDefaults: defaults, providers: [provider])
            .readDashboard(providerID: "stub")

        XCTAssertEqual(provider.refreshCount, 0)
        XCTAssertTrue(session.warnings.isEmpty)
        XCTAssertNil(defaults.data(forKey: "runway.layout.v1"))

        let leftView = session.buildView(displayMode: .remaining, resetMode: .relative)
        let usedView = session.buildView(displayMode: .used, resetMode: .absolute)
        XCTAssertEqual(leftView.totalCards, 1)
        XCTAssertEqual(leftView.usableCards, 1)
        XCTAssertEqual(usedView.displayMode, .used)
        XCTAssertEqual(usedView.resetMode, .absolute)

        guard case .tileGrid(_, let leftTiles) = leftView.allCards.first?.alwaysSegments.first,
              case .tileGrid(_, let usedTiles) = usedView.allCards.first?.alwaysSegments.first
        else {
            return XCTFail("Expected a tile grid segment for stub provider")
        }
        XCTAssertEqual(leftTiles.first?.valueText, "80%")
        XCTAssertEqual(leftTiles.first?.modeWord, "left")
        XCTAssertEqual(usedTiles.first?.valueText, "20%")
        XCTAssertEqual(usedTiles.first?.modeWord, "used")
    }

    func testWatchRefreshRevalidatesAccountStampAgainstPeerWrites() async throws {
        let defaults = defaults()
        let provider = StubProvider(id: "stub")
        provider.usedPercent = 20
        ProviderSnapshotCache(userDefaults: defaults)
            .store(await provider.refresh(), producedByIdentityKey: "acct-a")
        provider.refreshCount = 0

        let session = try await UsageReader(
            userDefaults: defaults,
            providers: [provider],
            identityKeysByCard: ["stub": "acct-a"]
        ).readDashboard(providerID: "stub")
        XCTAssertEqual(provider.refreshCount, 0)

        // Simulate the menu-bar app switching accounts and writing a fresh snapshot stamped for acct-b.
        let peerSnapshot = ProviderSnapshot(
            providerID: "stub",
            displayName: "Stub",
            lines: [.progress(label: "Weekly", used: 90, limit: 100, format: .percent)],
            refreshedAt: Date()
        )
        ProviderSnapshotCache(userDefaults: defaults)
            .store(peerSnapshot, producedByIdentityKey: "acct-b")

        // The session must reject the foreign-account snapshot rather than adopting it on a watch tick.
        provider.usedPercent = 35
        let warnings = await session.refresh(force: false)
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(provider.refreshCount, 1)

        let view = session.buildView(displayMode: .used, resetMode: .relative)
        guard case .tileGrid(_, let tiles) = view.allCards.first?.alwaysSegments.first else {
            return XCTFail("Expected tile grid")
        }
        XCTAssertEqual(tiles.first?.valueText, "35%")
    }

    func testWatchRefreshKeepsErrorWhenOnlyExpiredSnapshotIsOnDisk() async throws {
        let defaults = defaults()
        let provider = StubProvider(id: "stub")
        provider.refreshedAt = Date().addingTimeInterval(-RefreshSetting.interval - 60)
        ProviderSnapshotCache(userDefaults: defaults).store(await provider.refresh())
        provider.refreshCount = 0
        provider.refreshError = "Rate limited"

        let session = try await UsageReader(userDefaults: defaults, providers: [provider])
            .readDashboard(providerID: "stub")
        XCTAssertEqual(provider.refreshCount, 1)
        XCTAssertEqual(session.warnings, ["stub: Rate limited"])

        // During the error cooldown, an automatic watch tick skips network work; the expired
        // snapshot still on disk must not clear the refresh error.
        let tickWarnings = await session.refresh(force: false)
        XCTAssertEqual(provider.refreshCount, 1)
        XCTAssertEqual(tickWarnings, ["stub: Rate limited"])
        XCTAssertEqual(session.warnings, ["stub: Rate limited"])

        // Once the menu-bar app writes a genuinely fresh snapshot, the watch tick clears the error.
        let freshSnapshot = ProviderSnapshot(
            providerID: "stub",
            displayName: "Stub",
            lines: [.progress(label: "Weekly", used: 10, limit: 100, format: .percent)],
            refreshedAt: Date()
        )
        ProviderSnapshotCache(userDefaults: defaults).store(freshSnapshot)

        let recoveredWarnings = await session.refresh(force: false)
        XCTAssertEqual(provider.refreshCount, 1)
        XCTAssertTrue(recoveredWarnings.isEmpty)
        XCTAssertTrue(session.warnings.isEmpty)
    }

    func testWatchRefreshRetainsImportedPeerSnapshotAfterSubsequentPartialRefreshFailure() async throws {
        let defaults = defaults()
        let alpha = StubProvider(id: "alpha")
        alpha.usedPercent = 10
        let beta = StubProvider(id: "beta")
        beta.usedPercent = 20
        let cache = ProviderSnapshotCache(userDefaults: defaults)
        cache.store(await alpha.refresh())
        cache.store(await beta.refresh())
        alpha.refreshCount = 0
        beta.refreshCount = 0

        let session = try await UsageReader(userDefaults: defaults, providers: [alpha, beta])
            .readDashboard()

        // Peer writes a newer fresh snapshot for alpha; a cache-only watch tick imports it.
        let peerAlpha = ProviderSnapshot(
            providerID: "alpha",
            displayName: "Alpha",
            lines: [.progress(label: "Weekly", used: 45, limit: 100, format: .percent)],
            refreshedAt: Date()
        )
        ProviderSnapshotCache(userDefaults: defaults).store(peerAlpha)
        let importWarnings = await session.refresh(force: false)
        XCTAssertTrue(importWarnings.isEmpty)
        XCTAssertEqual(alpha.refreshCount, 0)

        // Later, alpha fails while beta succeeds on refresh; rebuilding rendered snapshots must
        // retain alpha's peer-imported 45% value rather than reverting to the initial 10%.
        alpha.refreshError = "Timeout"
        beta.usedPercent = 50
        let partialWarnings = await session.refresh(force: true)
        XCTAssertEqual(partialWarnings, ["alpha: Timeout"])

        let view = session.buildView(displayMode: .used, resetMode: .relative)
        let alphaCard = try XCTUnwrap(view.allCards.first { $0.id == "alpha" })
        guard case .tileGrid(_, let tiles) = alphaCard.alwaysSegments.first else {
            return XCTFail("Expected tile grid for alpha")
        }
        XCTAssertEqual(tiles.first?.valueText, "45%")
    }

    func testWatchRefreshRebuildsAccountAssemblyOnForceOrIdentityInvalidation() async throws {
        @MainActor final class ValidationBox {
            var state: TerminalDashboardSession.AssemblyValidation = .unchanged
            var rebuildCalls: [Bool] = []
        }

        let defaults = defaults()
        let oldProvider = StubProvider(id: "claude", displayName: "Claude — old@example.com")
        oldProvider.usedPercent = 20
        ProviderSnapshotCache(userDefaults: defaults)
            .store(await oldProvider.refresh(), producedByIdentityKey: "acct-a")
        oldProvider.refreshCount = 0

        let newProvider = StubProvider(id: "claude", displayName: "Claude — new@example.com")
        newProvider.usedPercent = 75

        let box = ValidationBox()
        let session = try await UsageReader(
            userDefaults: defaults,
            providers: [oldProvider],
            identityKeysByCard: ["claude": "acct-a"],
            validateAssemblyCache: { _, _ in box.state },
            rebuildSession: { force in
                box.rebuildCalls.append(force)
                return try await UsageReader(
                    userDefaults: defaults,
                    providers: [newProvider],
                    identityKeysByCard: ["claude": "acct-b"]
                ).readDashboard(providerID: "claude", force: force)
            }
        ).readDashboard(providerID: "claude")

        XCTAssertEqual(session.buildView().allCards.first?.title, "Claude — old@example.com")

        // Unchanged cache + fresh snapshot stays on the fast path with zero rebuilds.
        _ = await session.refresh(force: false)
        XCTAssertTrue(box.rebuildCalls.isEmpty)

        // Pressing `r` (`force: true`) must rebuild discovery and adopt the new account's title and usage.
        _ = await session.refresh(force: true)
        XCTAssertEqual(box.rebuildCalls, [true])
        let forcedView = session.buildView(displayMode: .used, resetMode: .relative)
        XCTAssertEqual(forcedView.allCards.first?.title, "Claude — new@example.com")
        guard case .tileGrid(_, let tiles) = forcedView.allCards.first?.alwaysSegments.first else {
            return XCTFail("Expected tile grid")
        }
        XCTAssertEqual(tiles.first?.valueText, "75%")

        // Invalidated assembly cache on an automatic tick (`force: false`) also triggers a rebuild.
        let session2 = try await UsageReader(
            userDefaults: defaults,
            providers: [oldProvider],
            identityKeysByCard: ["claude": "acct-a"],
            validateAssemblyCache: { _, _ in box.state },
            rebuildSession: { force in
                box.rebuildCalls.append(force)
                return try await UsageReader(
                    userDefaults: defaults,
                    providers: [newProvider],
                    identityKeysByCard: ["claude": "acct-b"]
                ).readDashboard(providerID: "claude", force: force)
            }
        ).readDashboard(providerID: "claude")
        box.state = .uncached
        _ = await session2.refresh(force: false)
        XCTAssertEqual(box.rebuildCalls, [true, false])
    }

    func testReadDashboardDeferredRefreshTracksPendingProvidersAndStreamsProgress() async throws {
        let defaults = defaults()
        let fresh = StubProvider(id: "fresh", displayName: "Fresh")
        fresh.usedPercent = 15
        let staleA = StubProvider(id: "stale-a", displayName: "Stale A")
        staleA.refreshedAt = Date().addingTimeInterval(-RefreshSetting.interval - 120)
        staleA.usedPercent = 40
        let staleB = StubProvider(id: "stale-b", displayName: "Stale B")

        let cache = ProviderSnapshotCache(userDefaults: defaults)
        cache.store(await fresh.refresh())
        cache.store(await staleA.refresh())
        fresh.refreshCount = 0
        staleA.refreshCount = 0
        staleA.refreshedAt = Date()
        staleA.usedPercent = 55
        staleB.usedPercent = 70

        let session = try await UsageReader(userDefaults: defaults, providers: [fresh, staleA, staleB])
            .readDashboard(deferRefresh: true)

        XCTAssertTrue(session.needsInitialRefresh)
        XCTAssertEqual(session.pendingRefreshProviderIDs, ["stale-a", "stale-b"])
        XCTAssertEqual(session.pendingRefreshTitles, ["Stale A", "Stale B"])
        XCTAssertNotNil(session.cachedLatestRefreshAt)
        // Nothing was refreshed over the network yet.
        XCTAssertEqual(fresh.refreshCount, 0)
        XCTAssertEqual(staleA.refreshCount, 0)
        XCTAssertEqual(staleB.refreshCount, 0)

        var progressEvents: [TerminalRefreshProgress] = []
        let warnings = await session.performInitialRefresh(force: false) { progress in
            progressEvents.append(progress)
        }
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertFalse(session.needsInitialRefresh)
        XCTAssertEqual(fresh.refreshCount, 0)
        XCTAssertEqual(staleA.refreshCount, 1)
        XCTAssertEqual(staleB.refreshCount, 1)
        XCTAssertEqual(progressEvents.map(\.completed), [1, 2])
        XCTAssertEqual(progressEvents.map(\.total), [2, 2])

        // Subsequent deferred read when everything is fresh reports no pending refresh.
        let warmSession = try await UsageReader(userDefaults: defaults, providers: [fresh, staleA, staleB])
            .readDashboard(deferRefresh: true)
        XCTAssertFalse(warmSession.needsInitialRefresh)
        XCTAssertTrue(warmSession.pendingRefreshProviderIDs.isEmpty)
        XCTAssertNil(warmSession.cachedLatestRefreshAt)
    }

    func testDeferredRefreshCoversFailuresForceFilteredProviderAndRebuildProgress() async throws {
        let defaults = defaults()
        let fresh = StubProvider(id: "fresh", displayName: "Fresh")
        let freshDate = Date().addingTimeInterval(-30)
        fresh.refreshedAt = freshDate
        let stale = StubProvider(id: "stale", displayName: "Stale")
        let staleDate = Date().addingTimeInterval(-RefreshSetting.interval - 300)
        stale.refreshedAt = staleDate

        let cache = ProviderSnapshotCache(userDefaults: defaults)
        cache.store(await fresh.refresh())
        cache.store(await stale.refresh())
        fresh.refreshCount = 0
        stale.refreshCount = 0

        // 1. `cachedLatestRefreshAt` reflects only pending stale providers, not fresh siblings;
        //    and a provider failure still completes progress (`1/1`) and populates warnings.
        stale.refreshError = "Network down"
        let failingSession = try await UsageReader(userDefaults: defaults, providers: [fresh, stale])
            .readDashboard(deferRefresh: true)
        XCTAssertEqual(failingSession.pendingRefreshProviderIDs, ["stale"])
        XCTAssertEqual(failingSession.cachedLatestRefreshAt?.timeIntervalSince1970 ?? 0, staleDate.timeIntervalSince1970, accuracy: 1)

        var failProgress: [TerminalRefreshProgress] = []
        let failWarnings = await failingSession.performInitialRefresh(force: false) { failProgress.append($0) }
        XCTAssertEqual(failWarnings, ["stale: Network down"])
        XCTAssertEqual(failProgress.map(\.completed), [1])
        XCTAssertEqual(failProgress.map(\.total), [1])

        // 2. `force: true` marks all enabled providers pending, even fresh ones.
        stale.refreshError = nil
        stale.refreshedAt = Date()
        let forcedSession = try await UsageReader(userDefaults: defaults, providers: [fresh, stale])
            .readDashboard(force: true, deferRefresh: true)
        XCTAssertEqual(forcedSession.pendingRefreshProviderIDs, ["fresh", "stale"])

        // 3. Single-provider filtered deferred read only marks that provider pending.
        let filteredSession = try await UsageReader(userDefaults: defaults, providers: [fresh, stale])
            .readDashboard(providerID: "stale", force: true, deferRefresh: true)
        XCTAssertEqual(filteredSession.pendingRefreshProviderIDs, ["stale"])
        var filteredProgress: [TerminalRefreshProgress] = []
        let filteredWarnings = await filteredSession.performInitialRefresh(force: true) { filteredProgress.append($0) }
        XCTAssertTrue(filteredWarnings.isEmpty)
        XCTAssertEqual(filteredProgress.count, 1)
        XCTAssertEqual(fresh.refreshCount, 0)

        // 4. Non-rebuild `refresh(force: false, onProgress:)` counts only stale providers (not fresh cache hits).
        let stale2 = StubProvider(id: "stale-2", displayName: "Stale 2")
        stale2.refreshedAt = Date().addingTimeInterval(-RefreshSetting.interval - 60)
        ProviderSnapshotCache(userDefaults: defaults).store(await stale2.refresh())
        stale2.refreshCount = 0
        stale2.refreshedAt = Date()
        let inPlaceSession = try await UsageReader(userDefaults: defaults, providers: [fresh, stale2])
            .readDashboard(deferRefresh: true)
        var inPlaceProgress: [TerminalRefreshProgress] = []
        _ = await inPlaceSession.refresh(force: false) { inPlaceProgress.append($0) }
        XCTAssertEqual(inPlaceProgress.map(\.completed), [1])
        XCTAssertEqual(inPlaceProgress.map(\.total), [1])

        // 5. `rebuildAndAdopt` emits initial (0/N) followed by per-provider completion events.
        let rebuildSession = try await UsageReader(
            userDefaults: defaults,
            providers: [fresh, stale],
            validateAssemblyCache: { _, _ in .unchanged },
            rebuildSession: { force in
                try await UsageReader(userDefaults: defaults, providers: [fresh, stale])
                    .readDashboard(force: force, deferRefresh: true)
            }
        ).readDashboard(deferRefresh: true)
        var rebuildProgress: [TerminalRefreshProgress] = []
        _ = await rebuildSession.refresh(force: true) { rebuildProgress.append($0) }
        XCTAssertEqual(rebuildProgress.map(\.completed), [0, 1, 2])
        XCTAssertEqual(rebuildProgress.map(\.total), [2, 2, 2])
    }

    func testRunwayLoggingApplyLevelReadsSuiteLogLevel() throws {
        let defaults = defaults()
        defaults.set(LogLevelSetting.error.rawValue, forKey: LogLevelSetting.key)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("runway-log-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let logFileURL = dir.appendingPathComponent("test.log")
        let priorSink = AppLog.sink
        defer {
            AppLog.flushFileSink()
            AppLog.sink = priorSink
            AppLog.reloadLevel(.info)
            try? FileManager.default.removeItem(at: dir)
        }
        let tempSink = LogFile(directory: dir, fileName: "test.log")
        tempSink.open()
        AppLog.sink = tempSink

        RunwayLogging.applyLevel(from: defaults)
        AppLog.info(.config, "suppressed-info-line")
        AppLog.error(.config, "visible-error-line")
        RunwayLogging.flushFileSink()

        let contents = try String(contentsOf: logFileURL, encoding: .utf8)
        XCTAssertFalse(contents.contains("suppressed-info-line"))
        XCTAssertTrue(contents.contains("visible-error-line"))
    }
}
