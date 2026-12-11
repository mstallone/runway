import Foundation
import Runway

struct DashboardRenderOptions: Sendable {
    var width: Int
    var colorMode: ColorMode
    var expandedCardIDs: Set<String>
    var expandAll: Bool
    var selectedCardID: String?
    var interactive: Bool
    var isRefreshing: Bool
    var spinnerFrame: Int
    var refreshProgress: TerminalRefreshProgress?
    var statusMessage: String?

    init(
        width: Int = 88,
        colorMode: ColorMode = .trueColor,
        expandedCardIDs: Set<String> = [],
        expandAll: Bool = false,
        selectedCardID: String? = nil,
        interactive: Bool = false,
        isRefreshing: Bool = false,
        spinnerFrame: Int = 0,
        refreshProgress: TerminalRefreshProgress? = nil,
        statusMessage: String? = nil
    ) {
        self.width = width
        self.colorMode = colorMode
        self.expandedCardIDs = expandedCardIDs
        self.expandAll = expandAll
        self.selectedCardID = selectedCardID
        self.interactive = interactive
        self.isRefreshing = isRefreshing
        self.spinnerFrame = spinnerFrame
        self.refreshProgress = refreshProgress
        self.statusMessage = statusMessage
    }
}

struct RenderedDashboard: Sendable {
    struct CardRange: Equatable, Sendable {
        let cardID: String
        let startLine: Int
        let endLine: Int
    }

    let headerLines: [String]
    let bodyLines: [String]
    let cardRanges: [CardRange]

    var allLines: [String] {
        headerLines + bodyLines
    }
}

enum DashboardRenderer {
    static let minimumWidth = 44
    private static let spinnerGlyphs = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    static func render(_ view: TerminalDashboardView, options: DashboardRenderOptions) -> RenderedDashboard {
        let palette = TerminalPalette(mode: options.colorMode)
        if options.width < minimumWidth {
            return renderNarrowFallback(width: max(1, options.width), palette: palette)
        }

        let boxWidth = min(options.width, options.interactive ? 124 : 108)
        let innerWidth = boxWidth - 4 // "│ " + content + " │"

        let header = renderHeader(view, boxWidth: boxWidth, innerWidth: innerWidth, options: options, palette: palette)
        var body: [String] = []
        var ranges: [RenderedDashboard.CardRange] = []

        if view.sections.isEmpty {
            body.append("")
            body.append(contentsOf: renderEmptyState(boxWidth: boxWidth, innerWidth: innerWidth, palette: palette))
        } else {
            for section in view.sections {
                body.append("")
                let sectionStart = body.count
                body.append(renderSectionHeader(section, boxWidth: boxWidth, palette: palette))

                let hasSelectedInSection = section.cards.contains { $0.id == options.selectedCardID }
                let borderColor = (options.interactive && hasSelectedInSection && !section.isGroupedFamily)
                    ? TerminalPalette.selectedBorder
                    : TerminalPalette.border

                body.append(palette.styled("╭" + String(repeating: "─", count: boxWidth - 2) + "╮", fg: borderColor))

                for (cardIndex, card) in section.cards.enumerated() {
                    if cardIndex > 0 {
                        body.append(palette.styled("├" + String(repeating: "─", count: boxWidth - 2) + "┤", fg: TerminalPalette.subtleRule))
                    }
                    let cardStart = cardIndex == 0 ? sectionStart : body.count
                    let isSelected = options.interactive && options.selectedCardID == card.id
                    let isExpanded = options.expandAll || options.expandedCardIDs.contains(card.id)
                    let cardLines = renderCardBody(
                        card,
                        in: section,
                        innerWidth: innerWidth,
                        isSelected: isSelected,
                        isExpanded: isExpanded,
                        options: options,
                        palette: palette
                    )
                    for line in cardLines {
                        body.append(wrapBoxLine(line, innerWidth: innerWidth, borderColor: borderColor, selectedBar: isSelected, palette: palette))
                    }
                    ranges.append(RenderedDashboard.CardRange(cardID: card.id, startLine: cardStart, endLine: body.count - 1))
                }

                body.append(palette.styled("╰" + String(repeating: "─", count: boxWidth - 2) + "╯", fg: borderColor))
                if let last = ranges.popLast() {
                    ranges.append(RenderedDashboard.CardRange(cardID: last.cardID, startLine: last.startLine, endLine: body.count - 1))
                }
            }
        }

        return RenderedDashboard(headerLines: header, bodyLines: body, cardRanges: ranges)
    }

    private static func renderNarrowFallback(width: Int, palette: TerminalPalette) -> RenderedDashboard {
        let line1 = TextMetrics.truncatePlain("RUNWAY: terminal too narrow (\(width) cols)", to: width)
        let line2 = TextMetrics.truncatePlain("Widen to \(minimumWidth)+ cols or use --json.", to: width)
        return RenderedDashboard(
            headerLines: [palette.styled(line1, fg: TerminalPalette.amber, bold: true)],
            bodyLines: [palette.styled(line2, fg: TerminalPalette.mutedText)],
            cardRanges: []
        )
    }

    // MARK: - Header

    private static func renderHeader(
        _ view: TerminalDashboardView,
        boxWidth: Int,
        innerWidth: Int,
        options: DashboardRenderOptions,
        palette: TerminalPalette
    ) -> [String] {
        let brand = palette.styled("Runway", fg: TerminalPalette.white, bold: true)
        let brandWidth = TextMetrics.visibleWidth(brand)
        let separator = palette.styled(" · ", fg: TerminalPalette.subtleRule)
        // Reserve room for "── " + brand + " ─ " + right + " ──"
        let rightBudget = max(0, boxWidth - brandWidth - 10)

        var coreParts: [String] = []
        if view.totalCards > 0 {
            let readyColor: RGB = view.usableCards == view.totalCards
                ? TerminalPalette.green
                : (view.usableCards > 0 ? TerminalPalette.amber : TerminalPalette.red)
            coreParts.append(palette.styled("\(view.usableCards) of \(view.totalCards) ready", fg: readyColor))
        }
        if let latest = view.latestRefreshAt {
            coreParts.append(palette.styled("Updated \(formatAge(from: latest, to: view.generatedAt))", fg: TerminalPalette.dimText))
        }

        // Fit core metadata first, then prepend refresh spinner or truncated status notice within remaining budget.
        var parts = coreParts
        if options.isRefreshing {
            let glyph = spinnerGlyphs[abs(options.spinnerFrame) % spinnerGlyphs.count]
            let label: String
            if let progress = options.refreshProgress, progress.total > 1 {
                label = "\(glyph) Refreshing (\(progress.completed)/\(progress.total))…"
            } else {
                label = "\(glyph) Refreshing…"
            }
            parts.insert(palette.styled(label, fg: TerminalPalette.sky, bold: true), at: 0)
        } else if let custom = options.statusMessage, !custom.isEmpty {
            let coreWidth = TextMetrics.visibleWidth(coreParts.joined(separator: separator))
            let availableForNotice = rightBudget - coreWidth - (coreParts.isEmpty ? 0 : 3)
            if availableForNotice >= 10 {
                let clipped = TextMetrics.truncatePlain(custom, to: availableForNotice)
                parts.insert(palette.styled(clipped, fg: TerminalPalette.amber), at: 0)
            } else if rightBudget >= 10 {
                parts = [palette.styled(TextMetrics.truncatePlain(custom, to: rightBudget), fg: TerminalPalette.amber)]
            }
        }

        var rightText = parts.joined(separator: separator)
        while parts.count > 1 && TextMetrics.visibleWidth(rightText) > rightBudget {
            parts.removeLast()
            rightText = parts.joined(separator: separator)
        }
        if TextMetrics.visibleWidth(rightText) > rightBudget {
            rightText = TextMetrics.truncateANSI(rightText, to: rightBudget, reset: palette.reset)
        }

        let leftCap = palette.styled("──", fg: TerminalPalette.subtleRule) + " " + brand
        let rightCap = rightText.isEmpty
            ? palette.styled("──", fg: TerminalPalette.subtleRule)
            : rightText + " " + palette.styled("──", fg: TerminalPalette.subtleRule)
        let usedWidth = TextMetrics.visibleWidth(leftCap) + TextMetrics.visibleWidth(rightCap)
        let middleSpace = boxWidth - usedWidth
        let headerLine: String
        if middleSpace >= 3 {
            let rule = palette.styled(String(repeating: "─", count: middleSpace - 2), fg: TerminalPalette.subtleRule)
            headerLine = "\(leftCap) \(rule) \(rightCap)"
        } else {
            headerLine = TextMetrics.joinLeftRight(left: leftCap, right: rightCap, width: boxWidth, minGap: 1, reset: palette.reset)
        }
        return [headerLine]
    }

    // MARK: - Section & Card

    private static func renderSectionHeader(_ section: TerminalSection, boxWidth: Int, palette: TerminalPalette) -> String {
        let left = " " + palette.styled(section.title, fg: TerminalPalette.white, bold: true)

        let right: String
        if section.isGroupedFamily {
            let color: RGB = section.usableCount == section.totalCount
                ? TerminalPalette.green
                : (section.usableCount > 0 ? TerminalPalette.amber : TerminalPalette.red)
            right = palette.styled("\(section.usableCount) of \(section.totalCount) ready", fg: color) + " "
        } else if let only = section.cards.first {
            right = formatCardMetaRight(only, palette: palette) + " "
        } else {
            right = ""
        }
        return TextMetrics.joinLeftRight(left: left, right: right, width: boxWidth, minGap: 2, reset: palette.reset)
    }

    private static func renderCardBody(
        _ card: TerminalCard,
        in section: TerminalSection,
        innerWidth: Int,
        isSelected: Bool,
        isExpanded: Bool,
        options: DashboardRenderOptions,
        palette: TerminalPalette
    ) -> [String] {
        var lines: [String] = []
        let showHeaderLine = section.isGroupedFamily || options.interactive || card.warning != nil || card.stalenessLabel != nil

        if showHeaderLine {
            let chevron: String
            if options.interactive {
                if card.hasOnDemandContent {
                    let chevronColor = isSelected ? TerminalPalette.selectedBorder : TerminalPalette.mutedText
                    chevron = palette.styled(isExpanded ? "▾ " : "▸ ", fg: chevronColor, bold: isSelected)
                } else {
                    chevron = isSelected ? palette.styled("• ", fg: TerminalPalette.selectedBorder, bold: true) : "  "
                }
            } else {
                chevron = ""
            }

            let titleText: String
            if section.isGroupedFamily {
                titleText = card.isExhausted
                    ? palette.styled(card.title, fg: TerminalPalette.dimText)
                    : palette.styled(card.title, fg: TerminalPalette.white, bold: true)
            } else if card.hasOnDemandContent {
                titleText = palette.styled(isExpanded ? "Details" : "Overview", fg: TerminalPalette.mutedText)
            } else {
                titleText = ""
            }

            let left = chevron + titleText
            let right = section.isGroupedFamily ? formatCardMetaRight(card, palette: palette) : formatSecondaryNotices(card, palette: palette)
            if TextMetrics.visibleWidth(left) > 0 || TextMetrics.visibleWidth(right) > 0 {
                lines.append(TextMetrics.joinLeftRight(left: left, right: right, width: innerWidth, minGap: 2, reset: palette.reset))
            }
        }

        if let message = card.message {
            lines.append(TextMetrics.truncateANSI(palette.styled("! \(message)", fg: TerminalPalette.amber), to: innerWidth, reset: palette.reset))
        }

        lines.append(contentsOf: renderSegments(card.alwaysSegments, innerWidth: innerWidth, expandedChart: false, palette: palette))

        if isExpanded && !card.onDemandSegments.isEmpty {
            lines.append(palette.styled(String(repeating: "┄", count: innerWidth), fg: TerminalPalette.subtleRule))
            lines.append(contentsOf: renderSegments(card.onDemandSegments, innerWidth: innerWidth, expandedChart: true, palette: palette))
        }
        return lines
    }

    private static func formatCardMetaRight(_ card: TerminalCard, palette: TerminalPalette) -> String {
        var parts: [String] = []
        if let credits = card.onDemandResetCredits, credits.count > 0 {
            parts.append(palette.styled("\(credits.count)r", fg: palette.severityColor(credits.severity)))
        }
        if let staleness = card.stalenessLabel {
            parts.append(palette.styled(staleness, fg: TerminalPalette.amber))
        }
        if card.warning != nil {
            parts.append(palette.styled("!", fg: TerminalPalette.amber, bold: true))
        }
        if let plan = card.plan, !plan.isEmpty {
            parts.append(palette.styled(plan, fg: TerminalPalette.mutedText))
        }
        return parts.joined(separator: palette.styled(" · ", fg: TerminalPalette.subtleRule))
    }

    private static func formatSecondaryNotices(_ card: TerminalCard, palette: TerminalPalette) -> String {
        var parts: [String] = []
        if let warning = card.warning {
            parts.append(palette.styled("! \(warning)", fg: TerminalPalette.amber))
        }
        if let detail = card.stalenessDetail {
            parts.append(palette.styled(detail, fg: TerminalPalette.dimText))
        }
        return parts.joined(separator: "  ")
    }

    // MARK: - Segments & Tiles

    private static func renderSegments(
        _ segments: [TerminalSegment],
        innerWidth: Int,
        expandedChart: Bool,
        palette: TerminalPalette
    ) -> [String] {
        var lines: [String] = []
        for (segmentIndex, segment) in segments.enumerated() {
            if segmentIndex > 0, case .tileGrid = segment { lines.append("") }
            switch segment {
            case .tileGrid(let preferredColumns, let tiles):
                lines.append(contentsOf: renderTileGrid(tiles: tiles, preferredColumns: preferredColumns, innerWidth: innerWidth, palette: palette))
            case .row(let item):
                lines.append(contentsOf: renderItemRow(item, innerWidth: innerWidth, expandedChart: expandedChart, palette: palette))
            }
        }
        return lines
    }

    private static func renderTileGrid(
        tiles: [TerminalLimitTile],
        preferredColumns: Int,
        innerWidth: Int,
        palette: TerminalPalette
    ) -> [String] {
        guard !tiles.isEmpty else { return [] }
        let gutter = 3
        let maxFitColumns = max(1, (innerWidth + gutter) / (20 + gutter))
        let columns = max(1, min(preferredColumns, min(tiles.count, maxFitColumns)))
        let totalTileSpace = max(columns * 12, innerWidth - gutter * (columns - 1))
        let baseTileWidth = totalTileSpace / columns
        let extraCells = totalTileSpace % columns
        let columnWidths = (0..<columns).map { baseTileWidth + ($0 < extraCells ? 1 : 0) }
        let spacer = String(repeating: " ", count: gutter)

        var lines: [String] = []
        let rowChunks = stride(from: 0, to: tiles.count, by: columns).map { Array(tiles[$0..<min($0 + columns, tiles.count)]) }
        for (chunkIndex, rowTiles) in rowChunks.enumerated() {
            if chunkIndex > 0 { lines.append("") }
            let renderedTiles = rowTiles.enumerated().map { renderTile($1, width: columnWidths[$0], palette: palette) }
            let rowCount = renderedTiles.map(\.count).max() ?? 0
            for lineIdx in 0..<rowCount {
                let joined = renderedTiles.enumerated().map { colIdx, tileLines in
                    let cell = lineIdx < tileLines.count ? tileLines[lineIdx] : ""
                    let padded = TextMetrics.padRight(cell, to: columnWidths[colIdx], reset: palette.reset)
                    return colIdx == 0 ? padded : spacer + padded
                }.joined()
                lines.append(joined)
            }
        }
        return lines
    }

    private static func renderTile(_ tile: TerminalLimitTile, width: Int, palette: TerminalPalette) -> [String] {
        let line1 = palette.styled(TextMetrics.truncatePlain(tile.title, to: width), fg: tile.hasData ? TerminalPalette.lightText : TerminalPalette.dimText)
        var readingLeft = palette.styled(tile.valueText, fg: tile.hasData ? TerminalPalette.white : TerminalPalette.dimText, bold: tile.hasData)
        if let word = tile.modeWord {
            readingLeft += " " + palette.styled(word, fg: TerminalPalette.mutedText)
        }
        let readingRight: String
        if tile.isBurningFast {
            let fullBadge = tile.runOutFull.map { "↓ \($0)" } ?? "↓"
            let compactBadge = tile.runOutCompact.map { "↓ \($0)" } ?? "↓"
            let leftWidth = TextMetrics.visibleWidth(readingLeft)
            let chosen = leftWidth + 1 + TextMetrics.visibleWidth(fullBadge) <= width
                ? fullBadge
                : (leftWidth + 1 + TextMetrics.visibleWidth(compactBadge) <= width ? compactBadge : "↓")
            readingRight = palette.styled(chosen, fg: TerminalPalette.red, bold: true)
        } else {
            readingRight = ""
        }
        let line2 = TextMetrics.joinLeftRight(left: readingLeft, right: readingRight, width: width, minGap: 1, reset: palette.reset)
        let line3 = palette.renderBar(fraction: tile.fraction, width: width, severity: tile.severity, paceTick: tile.paceTick)
        let timeText: String
        if let full = tile.timeFull {
            timeText = TextMetrics.visibleWidth(full) <= width
                ? full
                : TextMetrics.truncatePlain(tile.timeCompact ?? full, to: width)
        } else {
            timeText = ""
        }
        return [line1, line2, line3, palette.styled(timeText, fg: TerminalPalette.mutedText)]
    }

    private static func renderItemRow(
        _ item: TerminalItem,
        innerWidth: Int,
        expandedChart: Bool,
        palette: TerminalPalette
    ) -> [String] {
        switch item {
        case .limit(let tile):
            return renderTile(tile, width: innerWidth, palette: palette)
        case .exhausted(let row):
            return [TextMetrics.joinLeftRight(
                left: palette.styled(row.title, fg: TerminalPalette.dimText),
                right: palette.styled(row.resetNote, fg: TerminalPalette.dimText),
                width: innerWidth,
                minGap: 2,
                reset: palette.reset
            )]
        case .value(let row):
            var title = palette.styled(row.title, fg: row.hasData ? TerminalPalette.lightText : TerminalPalette.dimText)
            if !row.unknownModels.isEmpty { title += " " + palette.styled("!", fg: TerminalPalette.amber, bold: true) }
            let valuePrefix = row.expirySeverity.map { palette.styled("● ", fg: palette.severityColor($0)) } ?? ""
            let valueColor: RGB = (!row.hasData || row.isZeroUsage) ? TerminalPalette.dimText : TerminalPalette.white
            let value = valuePrefix + palette.styled(row.primaryValue, fg: valueColor, bold: row.hasData && !row.isZeroUsage)
            var out = [TextMetrics.joinLeftRight(left: title, right: value, width: innerWidth, minGap: 2, reset: palette.reset)]
            if let secondary = row.secondaryText, !secondary.isEmpty {
                out.append(TextMetrics.padLeft(palette.styled(secondary, fg: TerminalPalette.dimText), to: innerWidth, reset: palette.reset))
            }
            return out
        case .chart(let chart):
            let values = chart.points.map(\.value)
            let peakLabel = chart.points.max(by: { $0.value < $1.value }).map { "peak \($0.valueLabel)" } ?? ""
            if expandedChart && innerWidth >= 34 && chart.points.count >= 2 {
                var out = [TextMetrics.joinLeftRight(
                    left: palette.styled(chart.title, fg: TerminalPalette.lightText),
                    right: palette.styled(peakLabel, fg: TerminalPalette.mutedText),
                    width: innerWidth,
                    minGap: 2,
                    reset: palette.reset
                )]
                out.append(contentsOf: palette.renderBarChart(points: chart.points, width: innerWidth, height: 4))
                if let note = chart.note, !note.isEmpty {
                    out.append(palette.styled(TextMetrics.truncatePlain(note, to: innerWidth), fg: TerminalPalette.dimText))
                }
                return out
            }
            let left = palette.styled(chart.title, fg: TerminalPalette.lightText)
            let sparkWidth = max(8, min(28, innerWidth - TextMetrics.visibleWidth(left) - peakLabel.count - 4))
            let spark = palette.renderSparkline(values: values, maxWidth: sparkWidth)
            let right = peakLabel.isEmpty ? spark : "\(spark)  \(palette.styled(peakLabel, fg: TerminalPalette.mutedText))"
            return [TextMetrics.joinLeftRight(left: left, right: right, width: innerWidth, minGap: 2, reset: palette.reset)]
        }
    }

    private static func renderEmptyState(boxWidth: Int, innerWidth: Int, palette: TerminalPalette) -> [String] {
        let border = TerminalPalette.border
        return [
            palette.styled("╭" + String(repeating: "─", count: boxWidth - 2) + "╮", fg: border),
            wrapBoxLine(palette.styled("No enabled providers with cached or local usage.", fg: TerminalPalette.mutedText), innerWidth: innerWidth, borderColor: border, selectedBar: false, palette: palette),
            wrapBoxLine(palette.styled("Run `runway <provider> --force` or open Runway to configure providers.", fg: TerminalPalette.dimText), innerWidth: innerWidth, borderColor: border, selectedBar: false, palette: palette),
            palette.styled("╰" + String(repeating: "─", count: boxWidth - 2) + "╯", fg: border)
        ]
    }

    private static func wrapBoxLine(
        _ content: String,
        innerWidth: Int,
        borderColor: RGB,
        selectedBar: Bool,
        palette: TerminalPalette
    ) -> String {
        let leftEdge = selectedBar
            ? palette.styled("┃", fg: TerminalPalette.selectedBorder, bold: true)
            : palette.styled("│", fg: borderColor)
        let rightEdge = palette.styled("│", fg: borderColor)
        return "\(leftEdge) \(TextMetrics.padRight(content, to: innerWidth, reset: palette.reset)) \(rightEdge)"
    }

    static func formatAge(from date: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date).rounded(.down)))
        if seconds < 60 { return "just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)h \(minutes % 60)m ago" : "\(hours / 24)d ago"
    }
}
