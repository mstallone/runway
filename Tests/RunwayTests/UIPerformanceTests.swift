import AppKit
import Observation
import XCTest
import os
@testable import Runway

final class UIPerformanceTests: XCTestCase {
    @MainActor
    private final class DelayRuntime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor] = []
        let delay: Duration

        init(provider: Provider, delay: Duration) {
            self.provider = provider
            self.delay = delay
        }

        func refresh() async -> ProviderSnapshot {
            try? await Task.sleep(for: delay)
            return ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: [])
        }
    }

    func testTimeFormatSettingCachedShortTimeMatchesExplicitOverrides() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let date = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 17, minute: 30))!
        let usLocale = Locale(identifier: "en_US")

        let twelve = TimeFormatSetting.twelveHour.shortTime(date, base: usLocale)
        let twentyFour = TimeFormatSetting.twentyFourHour.shortTime(date, base: usLocale)
        XCTAssertEqual(twelve, TimeFormatSetting.twelveHour.shortTime(date, base: usLocale))
        XCTAssertEqual(twentyFour, TimeFormatSetting.twentyFourHour.shortTime(date, base: usLocale))
        XCTAssertNotEqual(twelve, twentyFour)

        // Exercise cache eviction (>32 entries) to verify repeated calls remain deterministic.
        let locales = Locale.availableIdentifiers.prefix(40).map(Locale.init(identifier:))
        for locale in locales {
            XCTAssertFalse(TimeFormatSetting.auto.shortTime(date, base: locale).isEmpty)
        }
        XCTAssertEqual(TimeFormatSetting.twelveHour.shortTime(date, base: usLocale), twelve)
        XCTAssertEqual(TimeFormatSetting.twentyFourHour.shortTime(date, base: usLocale), twentyFour)
    }

    func testWidgetRegistryPrecomputesSpendCapableProviderIDs() {
        let spendProvider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let nonSpendProvider = Provider(id: "copilot", displayName: "Copilot", icon: .providerMark("copilot"))
        let spendDescriptor = WidgetDescriptor(
            id: "claude.today",
            providerID: "claude",
            metricLabel: "Today",
            sample: WidgetData(title: "Today", icon: .providerMark("claude"), kind: .dollars, used: 1),
            isSpendTile: true
        )
        let limitDescriptor = WidgetDescriptor(
            id: "copilot.session",
            providerID: "copilot",
            metricLabel: "Session",
            sample: WidgetData(title: "Session", icon: .providerMark("copilot"), kind: .percent, used: 10, limit: 100),
            isSpendTile: false
        )

        let registry = WidgetRegistry(
            providers: [spendProvider, nonSpendProvider],
            descriptors: [spendDescriptor, limitDescriptor]
        )
        XCTAssertEqual(registry.spendCapableProviderIDs, ["claude"])
    }

    func testDirectLimitGridSizeMatchesSegmentedLimitGridSize() {
        func makeLimit(hasData: Bool) -> WidgetData {
            var data = WidgetData(title: "L", icon: .providerMark("claude"), kind: .percent, used: 20, limit: 100)
            data.hasData = hasData
            return data
        }
        func makeRow(hasData: Bool) -> WidgetData {
            var data = WidgetData(title: "Spend", icon: .providerMark("claude"), kind: .dollars, used: 5)
            data.hasData = hasData
            return data
        }

        let cases: [[WidgetData]] = [
            [],
            [makeRow(hasData: true)],
            [makeLimit(hasData: true), makeLimit(hasData: true), makeLimit(hasData: true)],
            [makeLimit(hasData: false), makeLimit(hasData: false)],
            [makeLimit(hasData: true), makeLimit(hasData: false), makeLimit(hasData: true)],
            [
                makeLimit(hasData: true),
                makeRow(hasData: true),
                makeLimit(hasData: true),
                makeLimit(hasData: true),
                makeLimit(hasData: false),
                makeLimit(hasData: true),
            ],
        ]

        for items in cases {
            let direct = MeterTileLayout.limitGridSize(items, data: { $0 })
            let segmented = MeterTileLayout.limitGridSize(MeterTileLayout.segments(items, data: { $0 }))
            XCTAssertEqual(direct, segmented)
        }
    }

    @MainActor
    func testWidgetDataStoreCacheInvalidatesOnSettingsAndSnapshotChangesAndPreservesObservation() {
        let suite = "runway.tests.uiperf.cache.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor(
            id: "claude.session",
            providerID: "claude",
            metricLabel: "Session",
            sample: WidgetData(title: "Session", icon: .providerMark("claude"), kind: .percent, used: 0, limit: 100)
        )
        let registry = WidgetRegistry(providers: [provider], descriptors: [descriptor])
        let store = WidgetDataStore(
            registry: registry,
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "cache"),
            defaults: defaults
        )

        store.snapshots["claude"] = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Session", used: 25, limit: 100, format: .percent)]
        )

        // Prime cache and verify `@Observable` tracking still fires on subsequent snapshot change.
        XCTAssertEqual(store.data(for: descriptor).used, 25)
        let didObserve = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.data(for: descriptor)
        } onChange: {
            didObserve.withLock { $0 = true }
        }
        store.snapshots["claude"] = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Session", used: 60, limit: 100, format: .percent)]
        )
        XCTAssertTrue(didObserve.withLock { $0 }, "Cached data(for:) must still subscribe callers to snapshots changes")
        XCTAssertEqual(store.data(for: descriptor).used, 60)

        // Verify display-mode toggles invalidate cached `WidgetData`.
        store.meterStyle = .used
        XCTAssertEqual(store.data(for: descriptor).displayMode, .used)
        store.resetDisplayMode = .absolute
        XCTAssertEqual(store.data(for: descriptor).resetDisplayMode, .absolute)
        store.alwaysShowPacing = true
        XCTAssertTrue(store.data(for: descriptor).alwaysShowPacing)
    }

    @MainActor
    func testRefreshAllBatchesInitialRefreshingProviderIDsInsertion() async {
        let suite = "runway.tests.uiperf.batch.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!

        let p1 = Provider(id: "alpha", displayName: "Alpha", icon: .providerMark("claude"))
        let p2 = Provider(id: "beta", displayName: "Beta", icon: .providerMark("codex"))
        let p3 = Provider(id: "gamma", displayName: "Gamma", icon: .providerMark("cursor"))
        let runtimes = [p1, p2, p3].map { DelayRuntime(provider: $0, delay: .milliseconds(80)) }
        let registry = WidgetRegistry(providers: [p1, p2, p3], descriptors: [])
        let store = WidgetDataStore(
            registry: registry,
            providers: runtimes,
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "cache"),
            defaults: defaults
        )

        let observedOnFirstChange = OSAllocatedUnfairLock<Set<String>?>(initialState: nil)
        withObservationTracking {
            _ = store.refreshingProviderIDs
        } onChange: {
            Task { @MainActor in
                let ids = store.refreshingProviderIDs
                observedOnFirstChange.withLock { $0 = ids }
            }
        }

        await store.refreshAll(force: true)
        XCTAssertEqual(observedOnFirstChange.withLock { $0 }, Set(["alpha", "beta", "gamma"]))
        XCTAssertTrue(store.refreshingProviderIDs.isEmpty)
    }

    @MainActor
    func testMenuBarAnalyticalToolTipRegionsCoverFullStripAcrossSegmentShapes() {
        let single = MenuBarContent.Metric(
            id: "claude.session", label: "Session", value: "84%", fraction: 0.84, isBounded: true, hasData: true
        )
        let stackedA = MenuBarContent.Metric(
            id: "codex.session", label: "Session", value: "91%", fraction: 0.91, isBounded: true, hasData: true
        )
        let stackedB = MenuBarContent.Metric(
            id: "codex.weekly", label: "Weekly", value: "100%", fraction: 1.0, isBounded: true, hasData: true
        )
        let content = MenuBarContent(
            groups: [
                .init(providerID: "claude", displayName: "Claude", icon: .providerMark("claude"), metrics: [single]),
                .init(providerID: "codex", displayName: "Codex", icon: .providerMark("codex"), metrics: [stackedA, stackedB]),
                .init(providerID: "cursor", displayName: "Cursor", icon: .providerMark("cursor"), metrics: []),
            ],
            bars: [single, stackedA, stackedB]
        )

        let imageSize = NSSize(width: 140, height: 20)
        let regions = MenuBarStripRenderer.textToolTipRegions(for: content, imageSize: imageSize)
        XCTAssertEqual(regions.map(\.displayName), ["Claude", "Codex", "Cursor"])
        XCTAssertEqual(regions[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(regions[0].rect.maxX, regions[1].rect.minX, accuracy: 0.001)
        XCTAssertEqual(regions[1].rect.maxX, regions[2].rect.minX, accuracy: 0.001)
        XCTAssertEqual(regions[2].rect.maxX, imageSize.width, accuracy: 0.001)
        // Icon-only segment must be narrower than segments with values.
        XCTAssertLessThan(regions[2].rect.width, regions[0].rect.width)
        XCTAssertLessThan(regions[2].rect.width, regions[1].rect.width)
    }

    @MainActor
    func testDashboardClockStartSkipsHalfMinuteInvalidationWithinThirtySeconds() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = DashboardClock(now: { now })
        // First open establishes the baseline timestamps.
        clock.start()
        let initialHalfMinute = clock.halfMinute
        clock.stop()

        // Reopen 10s later: `halfMinute` must not change (avoids re-rendering every dated tile).
        now = now.addingTimeInterval(10)
        let didChangeWithin30s = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = clock.halfMinute
        } onChange: {
            didChangeWithin30s.withLock { $0 = true }
        }
        clock.start()
        XCTAssertFalse(didChangeWithin30s.withLock { $0 })
        XCTAssertEqual(clock.halfMinute, initialHalfMinute)
        clock.stop()

        // Reopen after 30s: `halfMinute` updates immediately.
        now = initialHalfMinute.addingTimeInterval(30)
        clock.start()
        XCTAssertEqual(clock.halfMinute, now)
        clock.stop()

        // Backward system clock adjustment: `halfMinute` rebases immediately.
        now = initialHalfMinute.addingTimeInterval(-5)
        clock.start()
        XCTAssertEqual(clock.halfMinute, now)
        clock.stop()
    }

    @MainActor
    func testPopoverCloseCountBumpsOnlyOnCloseNotOnOpen() {
        let suite = "runway.tests.uiperf.closecount.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        let store = PopoverTransparencyStore(defaults: defaults, reduceTransparency: false, increaseContrast: false)
        XCTAssertEqual(store.popoverCloseCount, 0)

        let didChangeOnOpen = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.popoverCloseCount
        } onChange: {
            didChangeOnOpen.withLock { $0 = true }
        }
        store.setPopoverShown(true)
        XCTAssertFalse(didChangeOnOpen.withLock { $0 })
        XCTAssertEqual(store.popoverCloseCount, 0)

        // Closing bumps once; a redundant close is a no-op.
        store.setPopoverShown(false)
        XCTAssertEqual(store.popoverCloseCount, 1)
        store.setPopoverShown(false)
        XCTAssertEqual(store.popoverCloseCount, 1)

        // Reopening does not bump.
        store.setPopoverShown(true)
        XCTAssertEqual(store.popoverCloseCount, 1)
    }
}
