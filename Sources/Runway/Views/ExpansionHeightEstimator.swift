import CoreGraphics

/// Deterministic height estimation for a provider card's first caret expansion. Mirrors
/// `ResolvedCard.rows` exactly: applies metric applicability filtering, promotes On Demand rows when
/// Always Visible is empty after filtering, and sums per-row anatomy heights with per-side text-row
/// condensing.
enum ExpansionHeightEstimator {
    /// One saved widget resolved against the live account: its descriptor id, the row data the
    /// dashboard would render, and whether the account's plan lets it render at all.
    struct Row {
        let id: String
        let data: WidgetData
        let isApplicable: Bool
    }

    /// The rows the caret actually reveals: the applicability-filtered On Demand rows — or none
    /// when an empty (post-filter) Always Visible side promotes them above the caret. A compact
    /// notice prevents promotion and hides unavailable rows, matching the rendered card.
    static func expandedSectionRows(alwaysShown: [Row], expanded: [Row], hasNotice: Bool = false) -> [Row] {
        guard hasNotice || alwaysShown.contains(where: \.isApplicable) else { return [] }
        return expanded.filter { $0.isApplicable && (!hasNotice || $0.data.hasData) }
    }

    /// Ties a learned delta to the provider's revealed layout: the rendered segments (grid row
    /// counts, visible tile IDs, row order, and subtitle presence) plus quick-links presence.
    /// Customizing what sits behind the expander, an account/plan change shifting applicability, or
    /// data arriving that adds/removes a tile row all change the key so a stale height can't snap.
    static func deltaKey(providerID: String, revealedRows: [Row], hasLinks: Bool) -> String {
        let segments = MeterTileLayout.segments(revealedRows, data: \.data)
        let layoutKey = segments.map { segment -> String in
            switch segment {
            case .grid(let grid):
                return "g\(grid.rows.count):\(grid.tiles.map(\.id).joined(separator: ","))"
            case .row(let row):
                let suffix = row.data.unboundedSubtitle == nil ? "" : ":sub"
                return "r:\(row.id)\(suffix)"
            }
        }.joined(separator: ";")
        return "\(providerID)|\(layoutKey)\(hasLinks ? "|links" : "")"
    }

    /// The full expansion guess: every revealed row priced by its anatomy, plus the quick-links
    /// row. The real measurement replaces this within a couple of frames (with a small same-spring
    /// correction) and is remembered exactly afterwards.
    static func estimatedDelta(revealedRows: [Row], linkCount: Int) -> CGFloat {
        let datas = revealedRows.map(\.data)
        let condensed = WidgetData.condensedTextRowOffsets(in: datas)
        let segments = MeterTileLayout.segments(Array(datas.enumerated()), data: \.element)
        let rows = segments.reduce(CGFloat(0)) { sum, segment in
            switch segment {
            case .grid(let grid):
                sum + estimatedTileGridHeight(rows: grid.rows.count)
            case .row(let row):
                sum + estimatedRowHeight(row.element, condensedTop: condensed.contains(row.offset))
            }
        }
        let links = estimatedLinksRowHeight(linkCount: linkCount)
        // The hairline between Always Visible and On Demand exists only while the card is open.
        return rows + links + (rows + links > 0 ? MeterTileLayout.separatorRowHeight : 0)
    }

    /// One row's estimated rendered height, mirroring `WidgetRowView`'s anatomy branch by branch
    /// (chart → sparkline, bounded → the exhausted message or a lone tile, unbounded → one
    /// line plus optional subtitle) on the compact density constants. Line heights are rounded-up approximations of
    /// the resolved fonts; the settled measurement still corrects and learns the exact value, this
    /// only has to land close enough that the first toggle's correction is invisible.
    static func estimatedRowHeight(_ data: WidgetData, condensedTop: Bool) -> CGFloat {
        let density = DensitySetting.compact
        let labelLine: CGFloat = 15
        let supportingLine: CGFloat = 14
        if data.isChart, data.hasData {
            // `UsageSparkline` places its label beside the bars (`HStack`), so height is the max.
            return density.textRowPadding * 2 + max(labelLine, density.trendChartHeight)
        }
        if data.exhaustedWeeklyTitle != nil {
            return density.meterRowPadding * 2 + supportingLine
        }
        let top = condensedTop ? density.condensedTextRowTopPadding : density.textRowPadding
        let subtitle: CGFloat = data.unboundedSubtitle == nil ? 0 : supportingLine
        return top + density.textRowPadding + labelLine + subtitle
    }

    /// A tile grid's estimated height: its padding, its rows of tiles, and the gaps between them
    /// (see `MetricTileGrid`). Every tile is the same four-line height, whatever its state.
    static func estimatedTileGridHeight(rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return MeterTileLayout.topPadding + MeterTileLayout.bottomPadding
            + CGFloat(rows) * estimatedTileHeight + CGFloat(rows - 1) * MeterTileLayout.rowSpacing
    }

    /// One tile's four lines: name, reading, bar, time (see `MetricTileView`).
    static var estimatedTileHeight: CGFloat {
        let density = DensitySetting.compact
        let nameLine: CGFloat = 14
        let readingLine: CGFloat = 16
        let timeLine: CGFloat = 12
        return nameLine + readingLine + density.meterHeight + MeterTileLayout.barPadding * 2
            + timeLine + MeterTileLayout.tileLineSpacing * 3
    }

    /// The quick-links row's estimated height: small bordered buttons (~22pt) in up-to-three-across
    /// rows with the grid gap, inside the row's text paddings (see `ProviderLinksView`).
    static func estimatedLinksRowHeight(linkCount: Int) -> CGFloat {
        guard linkCount > 0 else { return 0 }
        let density = DensitySetting.compact
        let buttonRows = CGFloat((linkCount + 2) / 3)
        return density.textRowPadding * 2 + buttonRows * 22
            + (buttonRows - 1) * density.expandedGridSpacing
    }
}
