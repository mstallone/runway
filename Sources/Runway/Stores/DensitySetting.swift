import AppKit

/// Compact layout metrics for popover typography, rows, provider sections, and controls.
enum DensitySetting: Hashable, Sendable {
    case compact

    // MARK: - Type

    /// Row text: metric names (regular) and their readings (medium) share one size.
    var supportingPointSize: CGFloat { 11 }

    /// Provider name in the section header.
    var headerPointSize: CGFloat { 13 }

    /// Provider mark in the section header.
    var headerIconSize: CGFloat { 14 }

    /// Plan badge beside the provider name.
    var planBadgePointSize: CGFloat { 10 }

    // MARK: - Dimensions (4pt grid / 2pt half-steps)

    /// Capsule meter height.
    var meterHeight: CGFloat { 4 }

    /// Usage Trend sparkline height.
    var trendChartHeight: CGFloat { 14 }

    /// Vertical padding on a text row.
    var textRowPadding: CGFloat { 4 }

    /// Vertical padding on the bounded exhausted-week notice line.
    var meterRowPadding: CGFloat { 6 }

    /// Spacing between dashboard provider sections.
    var dashboardSectionSpacing: CGFloat { 12 }

    /// Tighter top padding when a text row directly follows another text row.
    var condensedTextRowTopPadding: CGFloat { 1 }

    /// Spacing between provider sections in management screens.
    var sectionSpacing: CGFloat { 8 }

    /// Gap between a grouped provider header and its card.
    var groupedHeaderToCardSpacing: CGFloat { 6 }

    /// Gap between a provider header and its card.
    var headerToCardSpacing: CGFloat { 4 }

    /// Vertical gutter inside a metric card (keeps the first/last row off the card edge).
    var cardGutter: CGFloat { 4 }

    /// Vertical padding on a Customize / Settings control row (toggles, pickers).
    var controlRowPadding: CGFloat { 6 }

    /// Top padding above the dashboard list.
    var contentTopPadding: CGFloat { 10 }

    /// Estimated Customize control-row height for the pre-measurement height seed
    /// (row content ≈ 24pt + `controlRowPadding` × 2).
    var estimatedMetricRowHeight: CGFloat { 36 }

    /// Gap between cells in the provider quick-links grid.
    var expandedGridSpacing: CGFloat { 4 }
}
