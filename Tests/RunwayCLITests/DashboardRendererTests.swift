import XCTest
import Runway
@testable import RunwayCLI

final class DashboardRendererTests: XCTestCase {
    func testSingleTokenPeakUsesANumericChartAxis() {
        let points = [
            TerminalChartPoint(label: "Mon", value: 0, valueLabel: "0 tokens"),
            TerminalChartPoint(label: "Tue", value: 1, valueLabel: "1 token")
        ]
        let lines = TerminalPalette(mode: .none).renderBarChart(points: points, width: 40)
        XCTAssertTrue(lines[0].hasPrefix("   1 │"), lines[0])
    }

    func testColorModeDetectionRespectsNoColorDumbTermAndTrueColor() {
        XCTAssertEqual(
            ColorMode.detect(environment: ["COLORTERM": "truecolor", "TERM": "xterm-256color"], noColorFlag: false, isTTY: true),
            .trueColor
        )
        XCTAssertEqual(
            ColorMode.detect(environment: ["TERM": "xterm-256color"], noColorFlag: false, isTTY: true),
            .ansi256
        )
        XCTAssertEqual(
            ColorMode.detect(environment: ["COLORTERM": "truecolor", "NO_COLOR": "1"], noColorFlag: false, isTTY: true),
            .none
        )
        XCTAssertEqual(
            ColorMode.detect(environment: ["COLORTERM": "truecolor", "TERM": "dumb"], noColorFlag: false, isTTY: true),
            .none
        )
        XCTAssertEqual(
            ColorMode.detect(environment: ["COLORTERM": "truecolor"], noColorFlag: true, isTTY: true),
            .none
        )
        XCTAssertEqual(
            ColorMode.detect(environment: ["COLORTERM": "truecolor"], noColorFlag: false, isTTY: false),
            .none
        )
    }

    func testProgressBarMaintainsExactVisibleWidthAcrossModes() {
        for mode in [ColorMode.none, .ansi256, .trueColor] {
            let palette = TerminalPalette(mode: mode)
            let bar = palette.renderBar(fraction: 0.43, width: 24, severity: .warning, paceTick: 0.65)
            XCTAssertEqual(TextMetrics.visibleWidth(bar), 24, "mode=\(mode)")
            let plain = TextMetrics.stripANSI(bar)
            XCTAssertTrue(plain.contains(mode == .none ? "|" : "┃"))
        }
    }

    func testRenderedBoxesAlignEveryRowToExactWidth() {
        let view = sampleDashboard()
        for width in [60, 84, 108] {
            for mode in [ColorMode.none, .trueColor] {
                let rendered = DashboardRenderer.render(
                    view,
                    options: DashboardRenderOptions(
                        width: width,
                        colorMode: mode,
                        expandAll: true,
                        selectedCardID: "claude@io",
                        interactive: true
                    )
                )
                let expectedBoxWidth = max(44, min(width, 124))
                for line in rendered.headerLines {
                    XCTAssertEqual(TextMetrics.visibleWidth(line), expectedBoxWidth, "header width mismatch at \(width)")
                }
                for line in rendered.bodyLines where !line.isEmpty {
                    XCTAssertEqual(TextMetrics.visibleWidth(line), expectedBoxWidth, "body width mismatch at \(width): \(TextMetrics.stripANSI(line))")
                }
            }
        }
    }

    func testOneShotRenderIncludesGroupedStatusPaceBadgeAndChart() {
        let rendered = DashboardRenderer.render(
            sampleDashboard(),
            options: DashboardRenderOptions(width: 92, colorMode: .none, expandAll: true)
        )
        let plain = rendered.allLines.joined(separator: "\n")
        XCTAssertTrue(plain.contains("── Runway"))
        XCTAssertTrue(plain.contains("1 of 2 ready"))
        XCTAssertTrue(plain.contains("1r · Ultra"))
        XCTAssertFalse(plain.contains("● 1r"))
        XCTAssertFalse(plain.contains("runway --watch"))
        XCTAssertTrue(plain.contains("Usage Exhausted"))
        XCTAssertTrue(plain.contains("↓ Out in 4h"))
        XCTAssertTrue(plain.contains("Usage Trend"))
        XCTAssertTrue(plain.contains("peak 120K tokens"))
        XCTAssertTrue(plain.contains("120K │"))
    }

    func testInspectDrawerRendersDetailsModelBarsAndExpiries() {
        let card = sampleDashboard().allCards[0]
        let lines = InspectDrawerRenderer.render(card: card, width: 92, maxHeight: 16, colorMode: .trueColor)
        XCTAssertFalse(lines.isEmpty)
        for line in lines {
            XCTAssertEqual(TextMetrics.visibleWidth(line), 92)
        }
        let plain = lines.map(TextMetrics.stripANSI).joined(separator: "\n")
        XCTAssertTrue(plain.contains("Inspect · claude-io"))
        XCTAssertTrue(plain.contains("Burning Fast"))
        XCTAssertTrue(plain.contains("~25% over limit"))
        XCTAssertTrue(plain.contains("Reset #1 expires in 14h"))
        XCTAssertTrue(plain.contains("Claude Opus"))
    }

    func testParseKeysDecodesArrowsPagingAndControlKeys() {
        let bytes: [UInt8] = [
            0x1B, 0x5B, 0x41,       // Up
            0x1B, 0x5B, 0x42,       // Down
            0x1B, 0x5B, 0x35, 0x7E, // PgUp
            0x1B, 0x5B, 0x36, 0x7E, // PgDn
            0x0D,                   // Enter
            0x20,                   // Space
            0x71,                   // q
            0x03                    // Ctrl-C
        ]
        XCTAssertEqual(
            TerminalScreen.parseKeys(from: bytes),
            [.up, .down, .pageUp, .pageDown, .enter, .space, .char("q"), .ctrlC]
        )
    }

    func testKeySequenceParserHandlesSplitSequencesAndApplicationArrows() {
        var parser = KeySequenceParser()
        // Split CSI Down arrow across two reads must not emit `.escape`.
        XCTAssertEqual(parser.feed([0x6A, 0x1B]), [.char("j")])
        XCTAssertEqual(parser.feed([0x5B, 0x42]), [.down])

        // Incomplete CSI split after `ESC [` buffers cleanly.
        XCTAssertEqual(parser.feed([0x1B, 0x5B]), [])
        XCTAssertEqual(parser.feed([0x41]), [.up])

        // Application-cursor SS3 arrows + Home/End (`ESC O A/B/H/F`).
        XCTAssertEqual(
            parser.feed([0x1B, 0x4F, 0x41, 0x1B, 0x4F, 0x42, 0x1B, 0x4F, 0x48, 0x1B, 0x4F, 0x46]),
            [.up, .down, .home, .end]
        )

        // Split CSI Down arrow right after bare `ESC` must NOT emit `.escape` prematurely.
        XCTAssertEqual(parser.feed([0x1B]), [])
        XCTAssertTrue(parser.hasPendingEscape)
        XCTAssertEqual(parser.feed([0x5B, 0x42]), [.down])
        XCTAssertFalse(parser.hasPendingEscape)

        // Standalone single-byte ESC emits `.escape` once flushed after the sequence timeout.
        XCTAssertEqual(parser.feed([0x1B]), [])
        XCTAssertTrue(parser.hasPendingEscape)
        XCTAssertEqual(parser.flushPendingEscape(), .escape)
        XCTAssertFalse(parser.hasPendingEscape)
    }

    func testViewportScrollDoesNotOscillateOnTallCard() {
        let tallCard = RenderedDashboard.CardRange(cardID: "tall", startLine: 5, endLine: 25)
        let first = ViewportScroll.adjust(scrollOffset: 0, selectedRange: tallCard, bodyBudget: 10, totalBodyLines: 40)
        XCTAssertEqual(first, 5)
        // Repeated renders with the same state stay pinned instead of oscillating.
        let second = ViewportScroll.adjust(scrollOffset: first, selectedRange: tallCard, bodyBudget: 10, totalBodyLines: 40)
        XCTAssertEqual(second, 5)
        // Manual scroll within a tall card (`Ctrl-D` / `]`) is preserved inside its range.
        let scrolledInside = ViewportScroll.adjust(scrollOffset: 9, selectedRange: tallCard, bodyBudget: 10, totalBodyLines: 40)
        XCTAssertEqual(scrolledInside, 9)
        // Overshooting the bottom edge clamps to the card's last valid viewport (`25 - 10 + 1 = 16`)
        // instead of snapping back to the top so the card's final lines remain reachable.
        let clampedBottom = ViewportScroll.adjust(scrollOffset: 17, selectedRange: tallCard, bodyBudget: 10, totalBodyLines: 40)
        XCTAssertEqual(clampedBottom, 16)
        XCTAssertEqual(
            ViewportScroll.adjust(scrollOffset: clampedBottom, selectedRange: tallCard, bodyBudget: 10, totalBodyLines: 40),
            16
        )
    }

    func testViewportScrollStepAdvancesPastShortCardsAndTraversesTallCards() {
        let ranges = [
            RenderedDashboard.CardRange(cardID: "c0", startLine: 0, endLine: 5),
            RenderedDashboard.CardRange(cardID: "c1", startLine: 7, endLine: 12),
            RenderedDashboard.CardRange(cardID: "c2", startLine: 14, endLine: 19),
            RenderedDashboard.CardRange(cardID: "tall", startLine: 21, endLine: 45),
            RenderedDashboard.CardRange(cardID: "c4", startLine: 47, endLine: 52),
        ]
        let budget = 16
        let total = 54

        // Starting on short card 0 at offset 0, stepping down moves both scrollOffset and selection
        // so the next `adjust(...)` keeps the scrolled viewport instead of snapping back to 0.
        let s1 = ViewportScroll.step(delta: 8, selectedIndex: 0, scrollOffset: 0, cardRanges: ranges, bodyBudget: budget, totalBodyLines: total)
        XCTAssertGreaterThan(s1.scrollOffset, 0)
        XCTAssertGreaterThan(s1.selectedIndex, 0)
        XCTAssertEqual(
            ViewportScroll.adjust(scrollOffset: s1.scrollOffset, selectedRange: ranges[s1.selectedIndex], bodyBudget: budget, totalBodyLines: total),
            s1.scrollOffset
        )

        // Stepping down from the top of a tall card scrolls inside it until its bottom edge, then advances.
        let tallStart = ViewportScroll.step(delta: 8, selectedIndex: 3, scrollOffset: 21, cardRanges: ranges, bodyBudget: budget, totalBodyLines: total)
        XCTAssertEqual(tallStart, ViewportScroll.StepResult(selectedIndex: 3, scrollOffset: 29))
        let tallBottom = ViewportScroll.step(delta: 8, selectedIndex: 3, scrollOffset: 29, cardRanges: ranges, bodyBudget: budget, totalBodyLines: total)
        XCTAssertEqual(tallBottom, ViewportScroll.StepResult(selectedIndex: 3, scrollOffset: 30))
        let pastTall = ViewportScroll.step(delta: 8, selectedIndex: 3, scrollOffset: 30, cardRanges: ranges, bodyBudget: budget, totalBodyLines: total)
        XCTAssertEqual(pastTall.selectedIndex, 4)
        XCTAssertEqual(pastTall.scrollOffset, 38)

        // Stepping up from the last card returns to the tall card, scrolls back up to its top, then earlier cards.
        let backToTall = ViewportScroll.step(delta: -8, selectedIndex: 4, scrollOffset: 38, cardRanges: ranges, bodyBudget: budget, totalBodyLines: total)
        XCTAssertEqual(backToTall.selectedIndex, 3)
        XCTAssertEqual(backToTall.scrollOffset, 30)
        let backToTop = ViewportScroll.step(delta: -8, selectedIndex: 1, scrollOffset: 7, cardRanges: ranges, bodyBudget: budget, totalBodyLines: total)
        XCTAssertEqual(backToTop.selectedIndex, 0)
        XCTAssertEqual(backToTop.scrollOffset, 0)
    }

    func testViewportScrollStepEdgeCasesAndMonotonicityInvariants() {
        // Empty ranges, zero budget, and out-of-range index never crash or overflow.
        XCTAssertEqual(
            ViewportScroll.step(delta: 4, selectedIndex: 0, scrollOffset: 0, cardRanges: [], bodyBudget: 10, totalBodyLines: 0),
            ViewportScroll.StepResult(selectedIndex: 0, scrollOffset: 0)
        )
        let single = [RenderedDashboard.CardRange(cardID: "only", startLine: 0, endLine: 4)]
        XCTAssertEqual(
            ViewportScroll.step(delta: 4, selectedIndex: 99, scrollOffset: 0, cardRanges: single, bodyBudget: 10, totalBodyLines: 5),
            ViewportScroll.StepResult(selectedIndex: 0, scrollOffset: 0)
        )
        XCTAssertEqual(
            ViewportScroll.step(delta: 4, selectedIndex: 0, scrollOffset: 0, cardRanges: single, bodyBudget: 0, totalBodyLines: 5),
            ViewportScroll.StepResult(selectedIndex: 0, scrollOffset: 0)
        )

        // Exact-height card (`cardHeight == bodyBudget`) and both peek branches.
        let peekRanges = [
            RenderedDashboard.CardRange(cardID: "c0", startLine: 0, endLine: 5),
            RenderedDashboard.CardRange(cardID: "c1", startLine: 7, endLine: 11),
            RenderedDashboard.CardRange(cardID: "c2", startLine: 13, endLine: 18),
            RenderedDashboard.CardRange(cardID: "exact", startLine: 20, endLine: 29),
            RenderedDashboard.CardRange(cardID: "c4", startLine: 31, endLine: 35),
        ]
        // Down peek: targetOffset=9 clips top of c1 (7..11), so c2 (13..18) fits cleanly inside 9..18.
        let downPeek = ViewportScroll.step(delta: 9, selectedIndex: 0, scrollOffset: 0, cardRanges: peekRanges, bodyBudget: 10, totalBodyLines: 36)
        XCTAssertEqual(downPeek, ViewportScroll.StepResult(selectedIndex: 2, scrollOffset: 9))
        // Exact-height card (20..29, height 10 == budget 10) has no interior scroll and advances to c4.
        let pastExact = ViewportScroll.step(delta: 5, selectedIndex: 3, scrollOffset: 20, cardRanges: peekRanges, bodyBudget: 10, totalBodyLines: 36)
        XCTAssertEqual(pastExact.selectedIndex, 4)
        // Last card at maxScroll stays clamped at last card.
        let atBottom = ViewportScroll.step(delta: 5, selectedIndex: 4, scrollOffset: 26, cardRanges: peekRanges, bodyBudget: 10, totalBodyLines: 36)
        XCTAssertEqual(atBottom, ViewportScroll.StepResult(selectedIndex: 4, scrollOffset: 26))

        // Deterministic property check across varied card layouts: stepping down never moves backward,
        // stepping up never moves forward, and `adjust` after `step` is always a fixed point.
        var seed: UInt64 = 0x5EED_CAFE_1234_5678
        func nextInt(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(upper))
        }
        for _ in 0..<40 {
            let count = 1 + nextInt(8)
            var cursor = 0
            var layout: [RenderedDashboard.CardRange] = []
            for i in 0..<count {
                let height = 2 + nextInt(20)
                layout.append(.init(cardID: "c\(i)", startLine: cursor, endLine: cursor + height - 1))
                cursor += height + 1
            }
            let total = cursor
            let budget = 2 + nextInt(18)
            let startIdx = nextInt(count)
            let startOffset = ViewportScroll.adjust(
                scrollOffset: nextInt(max(1, total)),
                selectedRange: layout[startIdx],
                bodyBudget: budget,
                totalBodyLines: total
            )
            let delta = 1 + nextInt(max(1, budget))

            let down = ViewportScroll.step(delta: delta, selectedIndex: startIdx, scrollOffset: startOffset, cardRanges: layout, bodyBudget: budget, totalBodyLines: total)
            XCTAssertGreaterThanOrEqual(down.selectedIndex, startIdx)
            XCTAssertGreaterThanOrEqual(down.scrollOffset, startOffset)
            XCTAssertEqual(
                ViewportScroll.adjust(scrollOffset: down.scrollOffset, selectedRange: layout[down.selectedIndex], bodyBudget: budget, totalBodyLines: total),
                down.scrollOffset
            )

            let up = ViewportScroll.step(delta: -delta, selectedIndex: startIdx, scrollOffset: startOffset, cardRanges: layout, bodyBudget: budget, totalBodyLines: total)
            XCTAssertLessThanOrEqual(up.selectedIndex, startIdx)
            XCTAssertLessThanOrEqual(up.scrollOffset, startOffset)
            XCTAssertEqual(
                ViewportScroll.adjust(scrollOffset: up.scrollOffset, selectedRange: layout[up.selectedIndex], bodyBudget: budget, totalBodyLines: total),
                up.scrollOffset
            )
        }
    }

    func testNarrowTerminalRendersCompactFallbackWithinWidth() {
        let rendered = DashboardRenderer.render(
            sampleDashboard(),
            options: DashboardRenderOptions(width: 30, colorMode: .none)
        )
        XCTAssertFalse(rendered.allLines.isEmpty)
        for line in rendered.allLines {
            XCTAssertLessThanOrEqual(TextMetrics.visibleWidth(line), 30)
        }
        XCTAssertTrue(rendered.allLines.joined(separator: " ").contains("narrow"))
    }

    func testLongHeaderStatusPreservesRunwayBrand() {
        let rendered = DashboardRenderer.render(
            sampleDashboard(),
            options: DashboardRenderOptions(
                width: 72,
                colorMode: .none,
                statusMessage: "Refresh failed: very long upstream provider error message that would otherwise push off the title"
            )
        )
        let headerLine = rendered.headerLines[0]
        XCTAssertEqual(TextMetrics.visibleWidth(headerLine), 72)
        XCTAssertTrue(headerLine.contains("Runway"))
    }

    func testInspectDrawerTruncatesLongTitleAndSignalsClippedLines() {
        let baseCard = sampleDashboard().allCards[0]
        let longCard = TerminalCard(
            id: baseCard.id,
            family: baseCard.family,
            title: "very-long-account-nickname-with-full-email@example-corporation.com",
            plan: baseCard.plan,
            isExhausted: baseCard.isExhausted,
            isUsable: baseCard.isUsable,
            refreshedAt: baseCard.refreshedAt,
            stalenessLabel: baseCard.stalenessLabel,
            stalenessDetail: baseCard.stalenessDetail,
            warning: baseCard.warning,
            message: baseCard.message,
            onDemandResetCredits: baseCard.onDemandResetCredits,
            alwaysSegments: baseCard.alwaysSegments,
            onDemandSegments: baseCard.onDemandSegments
        )
        let topDrawer = InspectDrawerRenderer.renderDetailed(card: longCard, width: 60, maxHeight: 6, colorMode: .none, scrollOffset: 0)
        XCTAssertEqual(topDrawer.lines.count, 6)
        XCTAssertTrue(topDrawer.isScrollable)
        XCTAssertEqual(topDrawer.scrollOffset, 0)
        for line in topDrawer.lines {
            XCTAssertEqual(TextMetrics.visibleWidth(line), 60)
        }
        XCTAssertTrue(topDrawer.lines.joined(separator: "\n").contains("more line"))

        // Scrolling down reaches the bottom of the clipped details and clamps cleanly.
        let bottomDrawer = InspectDrawerRenderer.renderDetailed(card: longCard, width: 60, maxHeight: 6, colorMode: .none, scrollOffset: 100)
        XCTAssertEqual(bottomDrawer.lines.count, 6)
        XCTAssertTrue(bottomDrawer.isScrollable)
        XCTAssertGreaterThan(bottomDrawer.scrollOffset, 0)
        let bottomText = bottomDrawer.lines.joined(separator: "\n")
        XCTAssertTrue(bottomText.contains("Claude Sonnet") || bottomText.contains("Local JSONL"))
        XCTAssertTrue(bottomText.contains("earlier line"))
    }

    func testFormatAgeNeverEmitsZeroMinutes() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        XCTAssertEqual(DashboardRenderer.formatAge(from: now.addingTimeInterval(-10), to: now), "just now")
        XCTAssertEqual(DashboardRenderer.formatAge(from: now.addingTimeInterval(-50), to: now), "just now")
        XCTAssertEqual(DashboardRenderer.formatAge(from: now.addingTimeInterval(-59), to: now), "just now")
        XCTAssertEqual(DashboardRenderer.formatAge(from: now.addingTimeInterval(-60), to: now), "1m ago")
        XCTAssertEqual(DashboardRenderer.formatAge(from: now.addingTimeInterval(-125), to: now), "2m ago")
    }

    func testPadRightAndLeftMaintainExactWidthWithWideCharacters() {
        // Double-width CJK chars straddling an odd truncation boundary must be padded to exact width.
        let wide = "日本語アカウント名"
        let paddedRight = TextMetrics.padRight(wide, to: 6)
        let paddedLeft = TextMetrics.padLeft(wide, to: 6)
        XCTAssertEqual(TextMetrics.visibleWidth(paddedRight), 6)
        XCTAssertEqual(TextMetrics.visibleWidth(paddedLeft), 6)
    }

    private func sampleDashboard() -> TerminalDashboardView {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let activeTile = TerminalLimitTile(
            id: "claude@io.weekly",
            title: "Weekly",
            valueText: "24%",
            modeWord: "left",
            fraction: 0.24,
            paceTick: 0.50,
            severity: .critical,
            isBurningFast: true,
            runOutFull: "Out in 4h",
            runOutCompact: "4h",
            timeFull: "Resets in 2d 6h",
            timeCompact: "in 2d 6h",
            statusLabel: "Burning Fast",
            detailRows: [
                TerminalDetailRow(label: "Projected", value: "~25% over limit"),
                TerminalDetailRow(label: "Est. Run-Out", value: "Today at 7:00 PM")
            ],
            detailNote: nil,
            hasData: true
        )
        let spendRow = TerminalValueRow(
            id: "claude@io.today",
            title: "Today",
            primaryValue: "$12.40 · 120K tokens",
            secondaryText: nil,
            isZeroUsage: false,
            hasData: true,
            modelBreakdown: [
                TerminalModelSpendRow(model: "Claude Opus", valueText: "$9.00 · 80K", share: 0.72),
                TerminalModelSpendRow(model: "Claude Sonnet", valueText: "$3.40 · 40K", share: 0.28)
            ],
            modelSourceNote: "Estimated locally",
            expiryLabels: [],
            expirySeverity: nil,
            unknownModels: []
        )
        let resetsRow = TerminalValueRow(
            id: "claude@io.resets",
            title: "Rate Limit Resets",
            primaryValue: "1 available",
            secondaryText: nil,
            isZeroUsage: false,
            hasData: true,
            modelBreakdown: [],
            modelSourceNote: nil,
            expiryLabels: ["in 14h"],
            expirySeverity: .critical,
            unknownModels: []
        )
        let chartRow = TerminalChartRow(
            id: "claude@io.trend",
            title: "Usage Trend",
            points: [
                TerminalChartPoint(label: "Nov 9", value: 40_000, valueLabel: "40K tokens"),
                TerminalChartPoint(label: "Nov 20", value: 120_000, valueLabel: "120K tokens"),
                TerminalChartPoint(label: "Dec 9", value: 80_000, valueLabel: "80K tokens")
            ],
            note: "From your Claude usage history (estimated)"
        )
        let activeCard = TerminalCard(
            id: "claude@io",
            family: "claude",
            title: "claude-io",
            plan: "Ultra",
            isExhausted: false,
            isUsable: true,
            refreshedAt: now.addingTimeInterval(-120),
            stalenessLabel: nil,
            stalenessDetail: nil,
            warning: nil,
            message: nil,
            onDemandResetCredits: TerminalResetCreditsBadge(count: 1, severity: .critical),
            alwaysSegments: [.tileGrid(columns: 1, tiles: [activeTile])],
            onDemandSegments: [.row(.value(resetsRow)), .row(.chart(chartRow)), .row(.value(spendRow))]
        )
        let exhaustedCard = TerminalCard(
            id: "claude@nb",
            family: "claude",
            title: "claude-nb",
            plan: "Ultra",
            isExhausted: true,
            isUsable: false,
            refreshedAt: now.addingTimeInterval(-120),
            stalenessLabel: nil,
            stalenessDetail: nil,
            warning: nil,
            message: nil,
            onDemandResetCredits: nil,
            alwaysSegments: [.row(.exhausted(TerminalExhaustedRow(
                id: "claude@nb.weekly",
                title: "Usage Exhausted",
                resetNote: "Resets in 1d 4h",
                detailRows: [TerminalDetailRow(label: "Resets", value: "Thu at 6:00 PM")]
            )))],
            onDemandSegments: []
        )
        return TerminalDashboardView(
            generatedAt: now,
            displayMode: .remaining,
            resetMode: .relative,
            sections: [
                TerminalSection(
                    id: "family:claude",
                    family: "claude",
                    title: "Claude",
                    isGroupedFamily: true,
                    usableCount: 1,
                    totalCount: 2,
                    cards: [activeCard, exhaustedCard]
                )
            ]
        )
    }
}
