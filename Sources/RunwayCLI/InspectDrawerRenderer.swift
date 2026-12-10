import Foundation
import Runway

/// Renders the docked bottom Inspect drawer in `--watch` mode for the currently selected card,
/// surfacing the same pace projections, complementary reset times, model spend bars, and reset-credit
/// expiries that Runway's macOS hover inspect cards show.
struct RenderedInspectDrawer: Sendable {
    let lines: [String]
    let scrollOffset: Int
    let isScrollable: Bool
}

enum InspectDrawerRenderer {
    static func render(
        card: TerminalCard,
        width: Int,
        maxHeight: Int,
        colorMode: ColorMode,
        scrollOffset: Int = 0
    ) -> [String] {
        renderDetailed(
            card: card,
            width: width,
            maxHeight: maxHeight,
            colorMode: colorMode,
            scrollOffset: scrollOffset
        ).lines
    }

    static func renderDetailed(
        card: TerminalCard,
        width: Int,
        maxHeight: Int,
        colorMode: ColorMode,
        scrollOffset: Int = 0
    ) -> RenderedInspectDrawer {
        guard maxHeight >= 5, width >= DashboardRenderer.minimumWidth else {
            return RenderedInspectDrawer(lines: [], scrollOffset: 0, isScrollable: false)
        }
        let palette = TerminalPalette(mode: colorMode)
        let boxWidth = min(width, 124)
        let innerWidth = boxWidth - 4

        var contentLines: [String] = []
        let allItems = flattenItems(card.alwaysSegments + card.onDemandSegments)
        for item in allItems {
            switch item {
            case .limit(let tile) where !tile.detailRows.isEmpty || tile.detailNote != nil:
                let status = tile.statusLabel.map { label -> String in
                    let prefix = tile.isBurningFast ? "↓ " : "● "
                    return palette.styled(prefix + label, fg: palette.severityColor(tile.severity), bold: tile.isBurningFast)
                } ?? ""
                contentLines.append(TextMetrics.joinLeftRight(
                    left: palette.styled(tile.title, fg: TerminalPalette.white, bold: true),
                    right: status,
                    width: innerWidth,
                    minGap: 2,
                    reset: palette.reset
                ))
                for row in tile.detailRows {
                    contentLines.append(TextMetrics.joinLeftRight(
                        left: "  " + palette.styled(row.label, fg: TerminalPalette.mutedText),
                        right: palette.styled(row.value, fg: TerminalPalette.lightText),
                        width: innerWidth,
                        minGap: 2,
                        reset: palette.reset
                    ))
                }
                if let note = tile.detailNote {
                    contentLines.append("  " + palette.styled(TextMetrics.truncatePlain(note, to: max(1, innerWidth - 2)), fg: TerminalPalette.dimText))
                }

            case .exhausted(let row) where !row.detailRows.isEmpty:
                contentLines.append(TextMetrics.joinLeftRight(
                    left: palette.styled(row.title, fg: TerminalPalette.white, bold: true),
                    right: palette.styled("● Exhausted", fg: TerminalPalette.red),
                    width: innerWidth,
                    minGap: 2,
                    reset: palette.reset
                ))
                for detail in row.detailRows {
                    contentLines.append(TextMetrics.joinLeftRight(
                        left: "  " + palette.styled(detail.label, fg: TerminalPalette.mutedText),
                        right: palette.styled(detail.value, fg: TerminalPalette.lightText),
                        width: innerWidth,
                        minGap: 2,
                        reset: palette.reset
                    ))
                }

            case .value(let row) where !row.expiryLabels.isEmpty:
                contentLines.append(palette.styled("\(row.title) Expiries", fg: TerminalPalette.white, bold: true))
                for (idx, expiry) in row.expiryLabels.prefix(4).enumerated() {
                    let dot = palette.styled("●", fg: palette.severityColor(row.expirySeverity ?? .normal))
                    contentLines.append("  \(dot) " + palette.styled("Reset #\(idx + 1) expires \(expiry)", fg: TerminalPalette.lightText))
                }

            case .value(let row) where !row.modelBreakdown.isEmpty:
                contentLines.append(TextMetrics.joinLeftRight(
                    left: palette.styled("\(row.title) · Models", fg: TerminalPalette.white, bold: true),
                    right: palette.styled(row.primaryValue, fg: TerminalPalette.mutedText),
                    width: innerWidth,
                    minGap: 2,
                    reset: palette.reset
                ))
                let barWidth = max(8, min(18, innerWidth / 4))
                for entry in row.modelBreakdown.prefix(5) {
                    let miniBar = palette.renderBar(fraction: entry.share, width: barWidth, severity: .normal)
                    let nameBudget = max(8, innerWidth - barWidth - TextMetrics.visibleWidth(entry.valueText) - 6)
                    let modelName = palette.styled(TextMetrics.padRight(TextMetrics.truncatePlain(entry.model, to: nameBudget), to: nameBudget), fg: TerminalPalette.lightText)
                    let valueText = palette.styled(entry.valueText, fg: TerminalPalette.mutedText)
                    contentLines.append(TextMetrics.truncateANSI("  \(modelName) \(miniBar) \(valueText)", to: innerWidth, reset: palette.reset))
                }
                if let note = row.modelSourceNote, !note.isEmpty {
                    contentLines.append("  " + palette.styled(TextMetrics.truncatePlain(note, to: max(1, innerWidth - 2)), fg: TerminalPalette.dimText))
                }

            default:
                break
            }
        }

        if let warning = card.warning ?? card.message {
            contentLines.append(palette.styled("! \(warning)", fg: TerminalPalette.amber))
        }
        if contentLines.isEmpty {
            contentLines.append(palette.styled("No additional pace or breakdown details for this card.", fg: TerminalPalette.dimText))
        }

        let maxBodyLines = max(1, maxHeight - 2)
        var clipped: [String]
        let clampedOffset: Int
        let isScrollable: Bool
        if contentLines.count > maxBodyLines {
            let visibleCount = max(1, maxBodyLines - 1)
            let maxOffset = max(0, contentLines.count - visibleCount)
            clampedOffset = min(max(0, scrollOffset), maxOffset)
            isScrollable = true
            let endIndex = min(contentLines.count, clampedOffset + visibleCount)
            clipped = Array(contentLines[clampedOffset..<endIndex])
            let hiddenBelow = contentLines.count - endIndex
            let hint: String
            if clampedOffset == 0 {
                hint = "… \(hiddenBelow) more line\(hiddenBelow == 1 ? "" : "s") (] / Ctrl-D to scroll)"
            } else if hiddenBelow > 0 {
                hint = "… ↑\(clampedOffset) / ↓\(hiddenBelow) more lines ([ / ] to scroll)"
            } else {
                hint = "… ↑\(clampedOffset) earlier line\(clampedOffset == 1 ? "" : "s") ([ / Ctrl-U to scroll)"
            }
            clipped.append(palette.styled(hint, fg: TerminalPalette.dimText))
        } else {
            clampedOffset = 0
            isScrollable = false
            clipped = contentLines
        }

        let border = TerminalPalette.selectedBorder
        let maxTitleWidth = max(6, boxWidth - 6)
        let rawTitle = " Inspect · \(card.title) "
        let headerTitle = TextMetrics.visibleWidth(rawTitle) <= maxTitleWidth
            ? rawTitle
            : " " + TextMetrics.truncatePlain("Inspect · \(card.title)", to: max(1, maxTitleWidth - 2)) + " "
        let ruleFill = max(1, boxWidth - 3 - TextMetrics.visibleWidth(headerTitle))
        let topBorder = palette.styled("╭─", fg: border)
            + palette.styled(headerTitle, fg: TerminalPalette.white, bold: true)
            + palette.styled(String(repeating: "─", count: ruleFill) + "╮", fg: border)
        let bottomBorder = palette.styled("╰" + String(repeating: "─", count: boxWidth - 2) + "╯", fg: border)

        var out: [String] = [topBorder]
        for line in clipped {
            let padded = TextMetrics.padRight(line, to: innerWidth, reset: palette.reset)
            out.append(palette.styled("│", fg: border) + " \(padded) " + palette.styled("│", fg: border))
        }
        out.append(bottomBorder)
        return RenderedInspectDrawer(lines: out, scrollOffset: clampedOffset, isScrollable: isScrollable)
    }

    private static func flattenItems(_ segments: [TerminalSegment]) -> [TerminalItem] {
        segments.flatMap { segment -> [TerminalItem] in
            switch segment {
            case .tileGrid(_, let tiles): tiles.map { .limit($0) }
            case .row(let item): [item]
            }
        }
    }
}
