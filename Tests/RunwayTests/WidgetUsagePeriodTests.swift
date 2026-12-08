import XCTest
@testable import Runway

/// The "No usage in this period" note is scoped to spend-period rows — Today / Yesterday /
/// Last 30 Days — through `WidgetData.isUsagePeriod`. A balance/availability row that happens to read
/// zero (Codex "Rate Limit Resets" with none available, an exhausted "Extra Usage" credit) is depleted,
/// not idle, so it stays off the note even though every selected value is zero.
@MainActor
final class WidgetUsagePeriodTests: XCTestCase {
    private let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))

    func testSpendTilesAreUsagePeriods() {
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        XCTAssertEqual(tiles.count, 3)
        XCTAssertTrue(tiles.allSatisfy { $0.sample.isUsagePeriod })
    }

    func testValuesAndCombinedDefaultToNotUsagePeriod() {
        // The exact shape the Codex balance rows use: `.values(...)` for Rate Limit Resets and
        // `.combined(...)` for Extra Usage credits, neither opting into a usage period.
        let resets = WidgetDescriptor.values(id: "codex.rateLimitResets", provider: provider,
                                             title: "Rate Limit Resets", metricLabel: "Rate Limit Resets")
        let credits = WidgetDescriptor.combined(id: "codex.credits", provider: provider,
                                                title: "Extra Usage", metricLabel: "Credits")
        XCTAssertFalse(resets.sample.isUsagePeriod)
        XCTAssertFalse(credits.sample.isUsagePeriod)
    }

    func testCodexBalanceRowsAreNotUsagePeriods() {
        let descriptors = CodexProvider().widgetDescriptors
        XCTAssertEqual(descriptors.first { $0.id == "codex.rateLimitResets" }?.sample.isUsagePeriod, false)
        XCTAssertEqual(descriptors.first { $0.id == "codex.credits" }?.sample.isUsagePeriod, false)
        // The spend tiles on the same provider do carry the flag.
        XCTAssertEqual(descriptors.first { $0.id == "codex.today" }?.sample.isUsagePeriod, true)
    }

    func testGrokRateLimitResetsIsAResetExpiryRowNotAUsagePeriod() {
        let descriptors = GrokProvider().widgetDescriptors
        XCTAssertEqual(descriptors.first { $0.id == "grok.rateLimitResets" }?.sample.isUsagePeriod, false)
        XCTAssertEqual(descriptors.first { $0.id == "grok.rateLimitResets" }?.sample.showsResetExpiries, true)
        XCTAssertEqual(descriptors.first { $0.id == "grok.rateLimitResets" }?.sample.traySuffix, "resets")
    }

    /// A depleted balance (every value zero, not a usage period) is depleted, not idle: no "No usage
    /// in this period" note on its value.
    func testZeroBalanceRowGetsNoNoUsageTooltip() {
        var row = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"), kind: .count, used: 0,
                             limit: nil, values: [MetricValue(number: 0, kind: .count)])
        row.isUsagePeriod = false
        XCTAssertTrue(row.isZeroUsage)
        XCTAssertNil(row.unboundedValueStructuredTooltip)
    }

    /// A zero spend day (every value zero, a usage period) says so.
    func testZeroSpendPeriodShowsTheNoUsageTooltip() {
        var row = WidgetData(title: "Today", icon: .providerMark("codex"), kind: .dollars, used: 0, limit: nil,
                             values: [MetricValue(number: 0, kind: .dollars),
                                      MetricValue(number: 0, kind: .count)])
        row.isUsagePeriod = true
        XCTAssertEqual(
            row.unboundedValueStructuredTooltip,
            StructuredTooltip(lines: ["No usage in this period"])
        )
    }

    func testNoUnknownModelsLeavesTriangleOff() {
        var row = WidgetData(title: "Yesterday", icon: .providerMark("cursor"), kind: .dollars, used: 0, limit: nil,
                             values: [MetricValue(number: 1.0, kind: .dollars)])
        XCTAssertFalse(row.hasUnknownModels)
        XCTAssertNil(row.unknownModelStructuredTooltip)
        // A no-data tile never raises the warning even if names somehow rode along.
        row.unknownModels = ["GLM 5.2"]
        row.hasData = false
        XCTAssertFalse(row.hasUnknownModels)
        XCTAssertNil(row.unknownModelStructuredTooltip)
    }

    func testZeroSpendPeriodWithSourceNoteKeepsTheNoUsageTooltip() {
        var row = WidgetData(title: "Last 30 Days", icon: .providerMark("cursor"), kind: .dollars, used: 0,
                             limit: nil,
                             values: [MetricValue(number: 0, kind: .dollars),
                                      MetricValue(number: 0, kind: .count, label: "tokens")])
        row.isUsagePeriod = true
        row.valueTooltipNote = WidgetData.cursorUsageHistoryNote

        XCTAssertEqual(row.unboundedDetail, "$0.00 · 0 tokens")
        XCTAssertEqual(
            row.unboundedValueStructuredTooltip,
            StructuredTooltip(lines: ["No usage in this period"], footnote: WidgetData.cursorUsageHistoryNote)
        )
    }

    func testUnknownModelStructuredTooltipFormatsTitleLinesAndFootnote() {
        var row = WidgetData(title: "Today", icon: .providerMark("cursor"), kind: .dollars, used: 0, limit: nil,
                             values: [MetricValue(number: 1.0, kind: .dollars)])
        row.unknownModels = ["GLM 5.2"]
        XCTAssertEqual(
            row.unknownModelStructuredTooltip,
            StructuredTooltip(title: "Unpriced Model", lines: ["• GLM 5.2"], footnote: "Excluded from spend total")
        )

        row.unknownModels = ["GLM 5.2", "Other Model"]
        XCTAssertEqual(
            row.unknownModelStructuredTooltip,
            StructuredTooltip(
                title: "Unpriced Models",
                lines: ["• GLM 5.2", "• Other Model"],
                footnote: "Excluded from spend total"
            )
        )
    }
}
