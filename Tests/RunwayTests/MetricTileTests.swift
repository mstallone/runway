import XCTest
@testable import Runway

final class MetricTileTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    /// Thursday, October 8, 2026, 10:00 AM Pacific.
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 10))!
    }

    private func meter(_ title: String = "Weekly", used: Double = 40) -> WidgetData {
        WidgetData(title: title, icon: .providerMark("codex"), kind: .percent, used: used, limit: 100)
    }

    // MARK: - Compact reset label

    func testRelativeCompactLabelIsTheBareCountdown() {
        let label = Formatters.compactWhenLabel(
            at: now.addingTimeInterval(2 * 86_400 + 6 * 3_600), mode: .relative, now: now, calendar: calendar
        )
        XCTAssertEqual(label, "2d 6h")
    }

    func testAbsoluteCompactLabelShortensWithDistance() {
        let today = now.addingTimeInterval(3 * 3_600)
        let saturday = now.addingTimeInterval(2 * 86_400)
        let nextMonth = now.addingTimeInterval(20 * 86_400)
        let time = TimeFormatSetting.current.shortTime(today)
        XCTAssertEqual(Formatters.compactWhenLabel(at: today, mode: .absolute, now: now, calendar: calendar), time)
        let weekdayLabel = Formatters.compactWhenLabel(at: saturday, mode: .absolute, now: now, calendar: calendar)
        XCTAssertEqual(weekdayLabel, "Sat \(TimeFormatSetting.current.shortTime(saturday))")
        XCTAssertEqual(
            Formatters.compactWhenLabel(at: nextMonth, mode: .absolute, now: now, calendar: calendar),
            Formatters.monthDayLabel(nextMonth)
        )
        XCTAssertEqual(
            Formatters.compactWhenLabel(at: now.addingTimeInterval(-60), mode: .absolute, now: now, calendar: calendar),
            Formatters.imminent
        )
    }

    // MARK: - Tile contents

    private func value(_ title: String = "Extra Usage") -> WidgetData {
        var data = WidgetData(title: title, icon: .providerMark("codex"), kind: .dollars, used: 2_300, limit: nil)
        data.values = [MetricValue(number: 2_300, kind: .dollars), MetricValue(number: 56_300, kind: .count, label: "credits")]
        return data
    }

    func testReadingSplitsNumberFromItsModeWord() {
        var data = meter(used: 38)
        data.displayMode = .remaining
        XCTAssertEqual(data.limitReading.value, "62%")
        XCTAssertEqual(data.limitReading.word, "left")
        data.displayMode = .used
        XCTAssertEqual(data.limitReading.word, "used")
        data.hasData = false
        XCTAssertEqual(data.limitReading.value, WidgetData.noDataHeadline)
        XCTAssertNil(data.limitReading.word)
    }

    func testTimeLineAlwaysLabelsTheResetClearly() {
        var data = meter()
        XCTAssertNil(data.tileTime(now: now, calendar: calendar), "No reset, nothing to print")
        data.resetsAt = now.addingTimeInterval(2 * 3_600 + 15 * 60)
        XCTAssertEqual(data.tileTime(now: now, calendar: calendar), "Resets in 2h 15m")
        // Imminent resets never print a bare "soon".
        data.resetsAt = now.addingTimeInterval(60)
        XCTAssertEqual(data.tileTime(now: now, calendar: calendar), "Resets soon")
        // Exact time mode prefixes cleanly too.
        data.resetDisplayMode = .absolute
        let laterToday = now.addingTimeInterval(3 * 3_600)
        data.resetsAt = laterToday
        XCTAssertEqual(
            data.tileTime(now: now, calendar: calendar),
            "Resets \(TimeFormatSetting.current.shortTime(laterToday))"
        )
        data.hasData = false
        XCTAssertEqual(data.tileTime(now: now, calendar: calendar), WidgetData.noDataSubtitle)
    }

    func testTileTimeLabelProvidesCompactFallbackForNarrowColumns() {
        var data = meter()
        XCTAssertNil(data.tileTimeLabel(now: now, calendar: calendar))

        // Relative countdowns drop only the "Resets " prefix ("in 2h 15m").
        data.resetsAt = now.addingTimeInterval(2 * 3_600 + 15 * 60)
        XCTAssertEqual(
            data.tileTimeLabel(now: now, calendar: calendar),
            .init(full: "Resets in 2h 15m", compact: "in 2h 15m")
        )

        // Imminent resets never drop "Resets" into a bare "soon".
        data.resetsAt = now.addingTimeInterval(60)
        XCTAssertEqual(
            data.tileTimeLabel(now: now, calendar: calendar),
            .init(full: "Resets soon", compact: nil)
        )

        // Exact timestamps drop the "Resets " prefix so tight 3-column tiles stay at 10pt.
        data.resetDisplayMode = .absolute
        let laterThisWeek = now.addingTimeInterval(3 * 86_400 + 2 * 3_600)
        data.resetsAt = laterThisWeek
        let expectedWhen = Formatters.compactWhenLabel(at: laterThisWeek, mode: .absolute, now: now, calendar: calendar)!
        XCTAssertEqual(
            data.tileTimeLabel(now: now, calendar: calendar),
            .init(full: "Resets \(expectedWhen)", compact: expectedWhen)
        )

        // Status lines have no compact variant.
        data.hasData = false
        XCTAssertEqual(
            data.tileTimeLabel(now: now, calendar: calendar),
            .init(full: WidgetData.noDataSubtitle, compact: nil)
        )
    }

    func testRunOutShowsBesideReadingWhileKeepingResetVisible() {
        typealias Row = WidgetData.TileDetail.Row
        var data = meter(used: 60)
        data.periodDurationMs = 5 * 3_600 * 1_000
        // 2h into a 5h window with 60% used → runs out in ~1h 20m, resets in 3h.
        let reset = now.addingTimeInterval(3 * 3_600)
        data.resetsAt = reset
        let state = data.meterState(now: now)
        // Line 4 keeps the reset time instead of swapping it out.
        XCTAssertEqual(data.tileTime(now: now, calendar: calendar), "Resets in 3h")
        // Run-out cue sits beside the reading with full and compact forms.
        let runOut = data.tileRunOut(for: state, now: now, calendar: calendar)
        XCTAssertEqual(runOut?.full.hasPrefix("Out in "), true)
        XCTAssertEqual(runOut?.compact.hasPrefix("Out "), false)

        // Hovering shows header + status + Projected, Est. Run-Out, and Resets in complementary format.
        let detail = data.tileDetail(for: state, now: now, calendar: calendar)
        XCTAssertEqual(detail?.title, "Weekly")
        XCTAssertEqual(detail?.status, .init(label: "Burning Fast", severity: .critical, symbol: "flame.fill"))
        XCTAssertEqual(detail?.rows.map(\.label), ["Projected", "Est. Run-Out", "Resets"])
        XCTAssertEqual(detail?.rows[1].value.hasPrefix("Today at "), true)
        let expectedReset = Formatters.whenLabel(at: reset, mode: .absolute, now: now, calendar: calendar)!
        let capitalizedReset = expectedReset.prefix(1).uppercased() + expectedReset.dropFirst()
        XCTAssertEqual(
            detail?.rows.last,
            Row(label: "Resets", value: capitalizedReset)
        )

        // Projected to land right at reset (no run-out before reset) shows no run-out cue.
        XCTAssertNil(data.tileRunOut(for: .runningOut(eta: nil, projectedFraction: 1), now: now, calendar: calendar))
    }

    func testTileDetailSaysOnlyWhatTheTileDoesNot() {
        typealias Row = WidgetData.TileDetail.Row
        XCTAssertNil(meter(used: 60).tileDetail(for: .level(.normal), now: now, calendar: calendar), "No reset, no pace: nothing to add")
        var noData = meter()
        noData.hasData = false
        XCTAssertNil(noData.tileDetail(for: .noData, now: now, calendar: calendar))

        var data = meter(used: 60)
        data.displayMode = .remaining
        let reset = now.addingTimeInterval(2 * 86_400)
        data.resetsAt = reset
        let rawExact = Formatters.whenLabel(at: reset, mode: .absolute, now: now, calendar: calendar)!
        let exact = rawExact.prefix(1).uppercased() + rawExact.dropFirst()
        // The tile counts down, so the detail gives the exact time and respects Used/Left mode.
        let healthyRemaining = data.tileDetail(for: .healthy(projectedFraction: 0.65), now: now, calendar: calendar)
        XCTAssertEqual(healthyRemaining?.title, "Weekly")
        XCTAssertEqual(healthyRemaining?.status, .init(label: "On Pace", severity: .normal))
        XCTAssertEqual(
            healthyRemaining?.rows,
            [Row(label: "Projected", value: "~35% left"), Row(label: "Resets", value: exact)]
        )
        // Switching to Used mode flips Projected to % used rather than mixing left/used.
        data.displayMode = .used
        let healthyUsed = data.tileDetail(for: .healthy(projectedFraction: 0.65), now: now, calendar: calendar)
        XCTAssertEqual(
            healthyUsed?.rows,
            [Row(label: "Projected", value: "~65% used"), Row(label: "Resets", value: exact)]
        )
        let spent = data.tileDetail(for: .spent, now: now, calendar: calendar)
        XCTAssertEqual(spent?.status, .init(label: "Exhausted", severity: .critical))
        XCTAssertEqual(spent?.rows, [Row(label: "Resets", value: exact)])
        // And the other way round.
        data.resetDisplayMode = .absolute
        let runningOut = data.tileDetail(for: .runningOut(eta: nil, projectedFraction: 1.12), now: now, calendar: calendar)
        XCTAssertEqual(runningOut?.status, .init(label: "Burning Fast", severity: .critical, symbol: "flame.fill"))
        XCTAssertEqual(
            runningOut?.rows,
            [Row(label: "Projected", value: "~12% over limit"), Row(label: "Resets", value: "in 2d 0h")]
        )

        // Fresh session carries a "Not Started" header status plus its explanation note.
        var fresh = meter("Session", used: 0)
        fresh.sessionStartSignal = .zeroUsage
        fresh.periodDurationMs = MetricPeriod.sessionMs
        fresh.resetsAt = now.addingTimeInterval(4 * 3_600)
        let freshDetail = fresh.tileDetail(for: .level(.normal), now: now, calendar: calendar)
        XCTAssertEqual(freshDetail?.title, "Session")
        XCTAssertEqual(freshDetail?.status, .init(label: "Not Started", severity: nil))
        XCTAssertEqual(freshDetail?.note, WidgetData.freshSessionTooltip)
    }

    func testExhaustedWeekIsNotATile() {
        var exhausted = meter(used: 100)
        exhausted.exhaustedWeeklyTitle = "Usage Exhausted"
        XCTAssertFalse(exhausted.isLimitTile)
        XCTAssertTrue(meter().isLimitTile)
    }

    // MARK: - Grid layout

    /// The grid shape as text: `2/2` is two equal-width tiles in a 2-column grid.
    private func shape(_ rows: [WidgetData], limitColumns: Int? = nil, hasOtherData: Bool = false) -> [String] {
        MeterTileLayout.segments(rows, data: { $0 }, limitColumns: limitColumns, hasOtherData: hasOtherData).map { segment in
            switch segment {
            case .grid(let grid): "\(grid.tiles.count)/\(grid.columns)"
            case .row(let row): "row:\(row.title)"
            }
        }
    }

    func testLimitsFillTheirGrid() {
        XCTAssertEqual(shape([meter()]), ["1/1"])
        XCTAssertEqual(shape([meter(), meter(), meter()]), ["3/3"])
        XCTAssertEqual(shape([meter(), meter(), meter(), meter()]), ["4/2"], "Four sit two by two")
        XCTAssertEqual(shape([meter(), meter(), meter(), meter()], limitColumns: 3), ["4/3"])
        XCTAssertEqual(
            shape([meter(), meter()], limitColumns: 3),
            ["2/2"],
            "Two limits fill two columns instead of leaving a blank third slot"
        )
        XCTAssertEqual(
            shape([meter()], limitColumns: 3),
            ["1/1"],
            "A lone limit fills the full card width even when a sibling account has more limits"
        )
        XCTAssertEqual(
            MeterTileLayout.Grid(tiles: Array(0..<5), columns: 3)
                .rows.map(\.count),
            [3, 2]
        )
    }

    func testPlainValuesAlwaysStayFullWidthRows() {
        XCTAssertEqual(shape([value()]), ["row:Extra Usage"])
        XCTAssertEqual(shape([meter(), value()]), ["1/1", "row:Extra Usage"])
        XCTAssertEqual(shape([meter(), meter("Session"), value()]), ["2/2", "row:Extra Usage"])
        XCTAssertEqual(
            shape([meter(), meter("Session"), meter("Fable"), value()]),
            ["3/3", "row:Extra Usage"]
        )
    }

    func testOtherRowsSplitTheGridInSavedOrder() {
        var chart = WidgetData(title: "Usage Trend", icon: .providerMark("codex"), kind: .count, used: 0, limit: nil)
        chart.isChart = true
        XCTAssertEqual(shape([meter(), chart, meter("Session")]), ["1/1", "row:Usage Trend", "1/1"])
    }

    func testLimitWithNoDataHoldsNoPlaceBesideOnesThatHaveIt() {
        var empty = meter("Extra Usage")
        empty.hasData = false
        XCTAssertEqual(shape([meter(), meter("Session"), empty]), ["2/2"])
        XCTAssertEqual(shape([empty]), ["1/1"], "With nothing else to show, it stays so the card is not blank")
        XCTAssertEqual(shape([empty], hasOtherData: true), [], "Hidden on the On Demand side when the card already has data")
    }

    func testAccountsOfOneProviderShareTheirLimitColumns() {
        let columns = MeterTileLayout.limitColumnsByFamily([
            (family: "claude", limits: 3), (family: "claude", limits: 4), (family: "claude", limits: 0),
            (family: "codex", limits: 1), (family: "cursor", limits: 4), (family: "kimi", limits: 0),
            (family: "antigravity", limits: 2), (family: "antigravity", limits: 4),
        ])
        XCTAssertEqual(columns, ["claude": 3, "codex": 1, "cursor": 2, "antigravity": 2])
        let cards = [[meter(), meter(), meter()], [meter(), value()]].map {
            MeterTileLayout.limitGridSize(MeterTileLayout.segments($0, data: { $0 }))
        }
        XCTAssertEqual(cards, [3, 1], "Plain values stay rows so the limit grid still reports its real size")
    }

    func testExhaustedWeekNoteFollowsResetModeAndHoverShowsComplementaryFormat() {
        typealias Row = WidgetData.TileDetail.Row
        var exhausted = meter(used: 100)
        exhausted.exhaustedWeeklyTitle = "Usage Exhausted"
        XCTAssertEqual(exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar), "Reset Time Unavailable")
        XCTAssertNil(exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar))

        let reset = now.addingTimeInterval(2 * 86_400)
        exhausted.resetsAt = reset
        let rawExact = Formatters.whenLabel(at: reset, mode: .absolute, now: now, calendar: calendar)!
        let exact = rawExact.prefix(1).uppercased() + rawExact.dropFirst()

        exhausted.resetDisplayMode = .relative
        XCTAssertEqual(exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar), "Resets in 2d 0h")
        XCTAssertEqual(
            exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar),
            WidgetData.TileDetail(
                title: "Weekly",
                status: .init(label: "Exhausted", severity: .critical),
                rows: [Row(label: "Resets", value: exact)]
            )
        )

        exhausted.resetDisplayMode = .absolute
        XCTAssertEqual(
            exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar),
            "Resets Sat \(TimeFormatSetting.current.shortTime(reset))"
        )
        XCTAssertEqual(
            exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar),
            WidgetData.TileDetail(
                title: "Weekly",
                status: .init(label: "Exhausted", severity: .critical),
                rows: [Row(label: "Resets", value: "in 2d 0h")]
            )
        )

        // Imminent future reset (<= 5m): countdown reads "Resets soon" while exact-time mode shows
        // the clock time (matching limit tiles); hover still offers the exact time from countdown mode.
        let imminentFuture = now.addingTimeInterval(60)
        exhausted.resetsAt = imminentFuture
        exhausted.resetDisplayMode = .relative
        XCTAssertEqual(exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar), "Resets soon")
        XCTAssertNotNil(exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar))
        exhausted.resetDisplayMode = .absolute
        XCTAssertEqual(
            exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar),
            "Resets \(TimeFormatSetting.current.shortTime(imminentFuture))"
        )
        XCTAssertNil(exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar))

        // Past-due reset: both modes read "Resets soon" and suppress a redundant hover card.
        exhausted.resetsAt = now.addingTimeInterval(-60)
        exhausted.resetDisplayMode = .relative
        XCTAssertEqual(exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar), "Resets soon")
        XCTAssertNil(exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar))
        exhausted.resetDisplayMode = .absolute
        XCTAssertEqual(exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar), "Resets soon")
        XCTAssertNil(exhausted.exhaustedWeeklyDetail(now: now, calendar: calendar))

        // 7+ days out in exact-time mode shows the month/day label without a time.
        let nextWeek = now.addingTimeInterval(7 * 86_400)
        exhausted.resetsAt = nextWeek
        exhausted.resetDisplayMode = .absolute
        XCTAssertEqual(
            exhausted.exhaustedWeeklyResetNote(now: now, calendar: calendar),
            "Resets \(Formatters.monthDayLabel(nextWeek))"
        )
    }

    // MARK: - Account availability

    private let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))

    private func row(_ data: WidgetData, limit key: String) -> ResolvedRow {
        let descriptor = WidgetDescriptor.percent(id: "codex.\(key)", provider: provider, title: data.title)
            .exportingLimit(key, unit: "percent")
        return ResolvedRow(
            widget: PlacedWidget(descriptorID: descriptor.id),
            descriptor: descriptor,
            data: WeeklyQuotaVisibility.presentation(data, descriptor: descriptor)
        )
    }

    private func card(always: [ResolvedRow], expanded: [ResolvedRow] = [], message: String? = nil) -> ResolvedCard {
        ResolvedCard(
            group: ProviderGroup(provider: provider, alwaysShownWidgets: [], expandedWidgets: []),
            message: message, isExpanded: false, hasExpandedContent: !expanded.isEmpty,
            alwaysRows: always, expandedRows: expanded, condensedIDs: []
        )
    }

    @MainActor
    func testAccountIsUsableUntilALimitIsSpent() {
        let weekly = row(meter(used: 40), limit: "weekly")
        XCTAssertTrue(AccountAvailability.isUsable(card(always: [weekly, row(meter("Session", used: 10), limit: "session")]), now: now))
        XCTAssertFalse(AccountAvailability.isUsable(card(always: [weekly, row(meter("Session", used: 100), limit: "session")]), now: now))
        XCTAssertFalse(
            AccountAvailability.isUsable(card(always: [weekly], expanded: [row(meter("Session", used: 100), limit: "session")]), now: now),
            "A spent limit tucked On Demand still counts"
        )
        XCTAssertFalse(
            AccountAvailability.isUsable(card(always: [], message: "Not logged in."), now: now),
            "An account whose usage did not load is not ready"
        )
    }

    @MainActor
    func testOnlyTheSharedWeekExhaustsTheAccount() {
        let week = row(meter(used: 100), limit: "weekly")
        XCTAssertEqual(week.data.exhaustedWeeklyTitle, "Usage Exhausted")
        XCTAssertTrue(AccountAvailability.isExhausted([week]))
        XCTAssertFalse(AccountAvailability.isUsable(card(always: [week]), now: now))

        // Shared weekly tucked On Demand (no exhaustedWeeklyTitle presentation) still exhausts
        // the account so the dashboard fades in sync with the menu bar.
        let rawWeeklyDescriptor = WidgetDescriptor.percent(id: "codex.weekly", provider: provider, title: "Weekly")
            .exportingLimit("weekly", unit: "percent")
        let onDemandWeek = ResolvedRow(
            widget: PlacedWidget(descriptorID: rawWeeklyDescriptor.id),
            descriptor: rawWeeklyDescriptor,
            data: meter(used: 100)
        )
        XCTAssertNil(onDemandWeek.data.exhaustedWeeklyTitle)
        XCTAssertTrue(AccountAvailability.isExhausted([onDemandWeek], now: now))
        XCTAssertFalse(AccountAvailability.isUsable(card(always: [row(meter("Session", used: 10), limit: "session")], expanded: [onDemandWeek]), now: now))

        // An independent pool (Spark) shows its own exhausted message or spent tile but leaves the
        // account usable whether it sits Always Visible or On Demand.
        let spark = row(meter("Spark Weekly", used: 100), limit: "sparkWeekly")
        XCTAssertEqual(spark.data.exhaustedWeeklyTitle, "Spark Usage Exhausted")
        let healthyWeek = row(meter(used: 20), limit: "weekly")
        XCTAssertFalse(AccountAvailability.isExhausted([spark, healthyWeek]))
        XCTAssertTrue(AccountAvailability.isUsable(card(always: [spark, healthyWeek]), now: now))

        let rawSparkDescriptor = WidgetDescriptor.percent(id: "codex.sparkWeekly", provider: provider, title: "Spark Weekly")
            .exportingLimit("sparkWeekly", unit: "percent")
        let onDemandSpark = ResolvedRow(
            widget: PlacedWidget(descriptorID: rawSparkDescriptor.id),
            descriptor: rawSparkDescriptor,
            data: meter("Spark Weekly", used: 100)
        )
        XCTAssertTrue(
            AccountAvailability.isUsable(card(always: [healthyWeek], expanded: [onDemandSpark]), now: now),
            "An On Demand spent independent pool must not mark the account unready"
        )
        XCTAssertFalse(AccountAvailability.isExhausted([row(meter("Session", used: 100), limit: "session")]))
    }
}
