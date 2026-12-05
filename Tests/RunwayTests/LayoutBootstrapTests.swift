import XCTest
@testable import Runway

@MainActor
final class LayoutBootstrapTests: XCTestCase {
    func testFreshInstallUsesCurrentDefaults() {
        let (persistence, _) = makePersistence("Fresh")

        let state = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )

        XCTAssertEqual(state.placed.map(\.descriptorID), ["claude.session", "claude.weekly"])
        XCTAssertEqual(state.pinnedMetricIDs, ["claude.session"])
        XCTAssertEqual(state.expandedMetricIDs, ["claude.weekly"])
        XCTAssertEqual(state.seededDefaultsToPersist, ["claude.session", "claude.weekly"])
        XCTAssertFalse(state.shouldPersistPins)
        XCTAssertTrue(state.shouldPersistExpanded)
        XCTAssertTrue(state.shouldPersistExpandOnEnable)
        XCTAssertFalse(state.shouldPersistPlaced)
    }

    func testExistingLayoutUsesLegacyBaselineWithoutRestoringRemovedMetric() {
        let (persistence, _) = makePersistence("ExistingBaseline")
        persistence.savePlaced([PlacedWidget(descriptorID: "claude.session")])

        let state = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )

        XCTAssertEqual(state.placed.map(\.descriptorID), ["claude.session"])
        XCTAssertFalse(state.expandedMetricIDs.contains("claude.weekly"))
        XCTAssertFalse(state.shouldPersistExpanded)
        XCTAssertFalse(state.shouldPersistPins)
        XCTAssertTrue(state.shouldPersistExpandOnEnable)
        XCTAssertFalse(state.shouldPersistPlaced)
        XCTAssertEqual(state.seededDefaultsToPersist, ["claude.session", "claude.weekly"])
    }

    func testPreviouslySeededMetricStaysOffWhenUserDisabledIt() {
        let (persistence, _) = makePersistence("UserDisabled")
        persistence.savePlaced([PlacedWidget(descriptorID: "claude.session")])
        persistence.saveSeededDefaults(["claude.session", "claude.weekly"])

        let state = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )

        XCTAssertEqual(state.placed.map(\.descriptorID), ["claude.session"])
        XCTAssertFalse(state.shouldPersistPlaced)
        XCTAssertNil(state.seededDefaultsToPersist)
    }

    func testUncustomizedFreshInstallUpgradeSeedsNewOnDemandMetricsBelowCaret() {
        // Launch 1 (fresh install) persists seededDefaults and expandedMetrics, but deliberately
        // does not persist `placed` until the user customizes a metric.
        let (persistence, _) = makePersistence("UncustomizedUpgrade")
        persistence.saveSeededDefaults(["claude.session"])
        persistence.saveExpandedMetrics([])

        // Launch 2 ships `claude.weekly` as a new default-on On Demand metric. Because `placed`
        // was never saved, `startingPlaced` falls back to the new defaults (which already include
        // `claude.weekly`). It must still be recognized as newly introduced and added to On Demand.
        let upgraded = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )
        XCTAssertEqual(upgraded.placed.map(\.descriptorID), ["claude.session", "claude.weekly"])
        XCTAssertTrue(upgraded.expandedMetricIDs.contains("claude.weekly"))
        XCTAssertTrue(upgraded.shouldPersistExpanded)
        XCTAssertFalse(upgraded.shouldPersistPlaced)
        XCTAssertEqual(upgraded.seededDefaultsToPersist, ["claude.session", "claude.weekly"])

        // Persist the upgraded seed markers, then simulate the user moving `claude.weekly` back
        // to Always Visible. Launch 3 must respect that choice and never pull it back down.
        if let seeded = upgraded.seededDefaultsToPersist {
            persistence.saveSeededDefaults(seeded)
        }
        persistence.saveExpandedMetrics([])

        let relaunched = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )
        XCTAssertFalse(relaunched.expandedMetricIDs.contains("claude.weekly"))
        XCTAssertFalse(relaunched.shouldPersistExpanded)
    }

    private func makeDefaultSet() -> LayoutDefaultSet {
        LayoutDefaultSet(
            metricIDs: ["claude.session", "claude.weekly"],
            migrationBaselineMetricIDs: ["claude.session", "claude.weekly"],
            pinnedMetricIDs: ["claude.session"],
            expandedMetricIDs: ["claude.weekly"]
        )
    }

    private func makePersistence(_ name: String) -> (LayoutPersistence, UserDefaults) {
        let suite = "RunwayTests.LayoutBootstrap.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (LayoutPersistence(defaults: defaults, storageKey: "layout"), defaults)
    }
}
