import XCTest
@testable import Runway
@testable import RunwayCLI

final class LoadingIndicatorTests: XCTestCase {
    func testFormatLineCoversSingleMultiEmptyAgeAndNarrowTruncation() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        // Single provider without prior cached snapshot.
        let single = LoadingIndicator.formatLine(
            frame: 0,
            pendingTitles: ["Claude"],
            progress: nil,
            cachedLatestRefreshAt: nil,
            now: now,
            width: 80,
            colorMode: .none
        )
        XCTAssertEqual(single, "⠋ Refreshing Claude…")

        // Zero-provider fallback (`total == 0`).
        let empty = LoadingIndicator.formatLine(
            frame: 3,
            pendingTitles: [],
            progress: nil,
            cachedLatestRefreshAt: nil,
            now: now,
            width: 80,
            colorMode: .none
        )
        XCTAssertEqual(empty, "⠸ Refreshing…")

        // Multi-provider with stale age suffix.
        let multi = LoadingIndicator.formatLine(
            frame: 1,
            pendingTitles: ["Claude", "Codex", "Cursor"],
            progress: TerminalRefreshProgress(completed: 1, total: 3),
            cachedLatestRefreshAt: now.addingTimeInterval(-12 * 60),
            now: now,
            width: 80,
            colorMode: .none
        )
        XCTAssertEqual(multi, "⠙ Refreshing 3 providers (1/3)… · Last updated 12m ago")

        // Moderately narrow terminal drops the age suffix cleanly while preserving the action.
        let narrow = LoadingIndicator.formatLine(
            frame: 2,
            pendingTitles: ["Claude", "Codex", "Cursor"],
            progress: TerminalRefreshProgress(completed: 2, total: 3),
            cachedLatestRefreshAt: now.addingTimeInterval(-12 * 60),
            now: now,
            width: 34,
            colorMode: .none
        )
        XCTAssertEqual(narrow, "⠹ Refreshing 3 providers (2/3)…")
        XCTAssertLessThanOrEqual(TextMetrics.visibleWidth(narrow), 34)

        // Very narrow terminal truncates the action itself without exceeding width.
        let tiny = LoadingIndicator.formatLine(
            frame: 4,
            pendingTitles: ["Very Long Provider Name That Overflows"],
            progress: nil,
            cachedLatestRefreshAt: now.addingTimeInterval(-12 * 60),
            now: now,
            width: 18,
            colorMode: .trueColor
        )
        XCTAssertLessThanOrEqual(TextMetrics.visibleWidth(tiny), 18)
    }

    func testDashboardHeaderDisplaysRefreshProgressWhenMultipleProvidersRefresh() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let card = TerminalCard(
            id: "claude",
            family: "claude",
            title: "Claude",
            plan: nil,
            isExhausted: false,
            isUsable: true,
            refreshedAt: now,
            stalenessLabel: nil,
            stalenessDetail: nil,
            warning: nil,
            message: nil,
            onDemandResetCredits: nil,
            alwaysSegments: [],
            onDemandSegments: []
        )
        let view = TerminalDashboardView(
            generatedAt: now,
            displayMode: .remaining,
            resetMode: .relative,
            sections: [
                TerminalSection(
                    id: "claude",
                    family: "claude",
                    title: "Claude",
                    isGroupedFamily: false,
                    usableCount: 1,
                    totalCount: 1,
                    cards: [card]
                )
            ]
        )

        let multi = DashboardRenderer.render(
            view,
            options: DashboardRenderOptions(
                width: 96,
                colorMode: .none,
                interactive: true,
                isRefreshing: true,
                spinnerFrame: 0,
                refreshProgress: TerminalRefreshProgress(completed: 2, total: 5)
            )
        )
        XCTAssertTrue(multi.headerLines.joined().contains("⠋ Refreshing (2/5)…"))

        let single = DashboardRenderer.render(
            view,
            options: DashboardRenderOptions(
                width: 96,
                colorMode: .none,
                interactive: true,
                isRefreshing: true,
                spinnerFrame: 0,
                refreshProgress: TerminalRefreshProgress(completed: 0, total: 1)
            )
        )
        XCTAssertTrue(single.headerLines.joined().contains("⠋ Refreshing…"))
    }

    @MainActor
    func testDisabledLoadingSpinnerIsSafeNoOp() {
        let spinner = TerminalLoadingSpinner(
            pendingTitles: ["Claude", "Codex"],
            cachedLatestRefreshAt: Date(),
            colorMode: .none,
            enabled: false
        )
        spinner.start()
        spinner.update(progress: TerminalRefreshProgress(completed: 1, total: 2))
        spinner.stop()
        spinner.stop()
    }
}
