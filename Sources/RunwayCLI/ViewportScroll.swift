import Foundation

/// Pure viewport scrolling logic for `--watch`, kept independent of terminal I/O for direct testing.
enum ViewportScroll {
    struct StepResult: Equatable {
        let selectedIndex: Int
        let scrollOffset: Int
    }

    /// Adjusts `scrollOffset` so `selectedRange` is visible without oscillating when a single card
    /// is taller than `bodyBudget`.
    static func adjust(
        scrollOffset: Int,
        selectedRange: RenderedDashboard.CardRange?,
        bodyBudget: Int,
        totalBodyLines: Int
    ) -> Int {
        guard bodyBudget > 0 else { return 0 }
        var next = scrollOffset
        if let range = selectedRange {
            let cardHeight = range.endLine - range.startLine + 1
            if cardHeight >= bodyBudget {
                // Tall card: clamp within its top..bottom window so manual scroll reaches its final
                // lines without resetting to the top or oscillating across renders.
                let maxCardScroll = range.endLine - bodyBudget + 1
                if next < range.startLine {
                    next = range.startLine
                } else if next > maxCardScroll {
                    next = maxCardScroll
                }
            } else if range.startLine < next {
                next = range.startLine
            } else if range.endLine >= next + bodyBudget {
                next = range.endLine - bodyBudget + 1
            }
        }
        let maxScroll = max(0, totalBodyLines - bodyBudget)
        return min(max(0, next), maxScroll)
    }

    /// Handles `Ctrl-D`/`]` (positive `delta`) and `Ctrl-U`/`[` (negative `delta`).
    ///
    /// Scrolls line-by-line within a tall selected card first; once at its edge (or when the
    /// selected card is shorter than the viewport), advances the viewport and moves selection onto
    /// a card inside the new viewport so scroll keys never snap back or feel dead.
    static func step(
        delta: Int,
        selectedIndex: Int,
        scrollOffset: Int,
        cardRanges: [RenderedDashboard.CardRange],
        bodyBudget: Int,
        totalBodyLines: Int
    ) -> StepResult {
        guard !cardRanges.isEmpty, bodyBudget > 0, delta != 0 else {
            return StepResult(selectedIndex: selectedIndex, scrollOffset: scrollOffset)
        }
        let clampedIndex = min(max(0, selectedIndex), cardRanges.count - 1)
        let maxScroll = max(0, totalBodyLines - bodyBudget)
        let current = cardRanges[clampedIndex]
        let cardHeight = current.endLine - current.startLine + 1

        // 1. Inside a tall card that still has room to scroll in `delta`'s direction: scroll within it.
        if cardHeight >= bodyBudget {
            let minCardScroll = current.startLine
            let maxCardScroll = current.endLine - bodyBudget + 1
            if delta > 0, scrollOffset < maxCardScroll {
                let nextOffset = min(maxCardScroll, scrollOffset + delta)
                return StepResult(selectedIndex: clampedIndex, scrollOffset: min(nextOffset, maxScroll))
            }
            if delta < 0, scrollOffset > minCardScroll {
                let nextOffset = max(minCardScroll, scrollOffset + delta)
                return StepResult(selectedIndex: clampedIndex, scrollOffset: max(0, nextOffset))
            }
        }

        // 2. Advance the viewport by `delta` and move selection onto a card visible in the target
        //    window so the next `adjust(...)` keeps the scrolled position instead of snapping back.
        let targetOffset = min(max(0, scrollOffset + delta), maxScroll)
        let viewportBottom = targetOffset + bodyBudget - 1

        if delta > 0 {
            var nextIndex = cardRanges.indices.first { idx in
                idx > clampedIndex && cardRanges[idx].endLine >= targetOffset
            } ?? (cardRanges.count - 1)

            // If only the bottom tail of a short card peeks into `targetOffset`, prefer the next
            // card when it fits completely inside the new viewport so `adjust` won't snap up.
            if nextIndex + 1 < cardRanges.count {
                let candidate = cardRanges[nextIndex]
                let candidateHeight = candidate.endLine - candidate.startLine + 1
                if candidateHeight < bodyBudget,
                   candidate.startLine < targetOffset,
                   cardRanges[nextIndex + 1].endLine <= viewportBottom {
                    nextIndex += 1
                }
            }

            let nextOffset = adjust(
                scrollOffset: targetOffset,
                selectedRange: cardRanges[nextIndex],
                bodyBudget: bodyBudget,
                totalBodyLines: totalBodyLines
            )
            return StepResult(selectedIndex: nextIndex, scrollOffset: nextOffset)
        } else {
            var nextIndex = cardRanges.indices.last { idx in
                idx < clampedIndex && cardRanges[idx].startLine <= viewportBottom
            } ?? 0

            // Symmetrically, if only the top edge of a short card peeks into `viewportBottom`,
            // prefer the previous card when it fits completely inside the new viewport.
            if nextIndex > 0 {
                let candidate = cardRanges[nextIndex]
                let candidateHeight = candidate.endLine - candidate.startLine + 1
                if candidateHeight < bodyBudget,
                   candidate.endLine > viewportBottom,
                   cardRanges[nextIndex - 1].startLine >= targetOffset {
                    nextIndex -= 1
                }
            }

            let nextOffset = adjust(
                scrollOffset: targetOffset,
                selectedRange: cardRanges[nextIndex],
                bodyBudget: bodyBudget,
                totalBodyLines: totalBodyLines
            )
            return StepResult(selectedIndex: nextIndex, scrollOffset: nextOffset)
        }
    }
}
