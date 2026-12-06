import CoreGraphics

/// How a card lays out its Always Visible or On Demand rows. Limits become a grid of equal-width
/// tiles; everything else (balances, spend rows, charts, the exhausted-week message) stays a
/// full-width row in its saved place. Shared by the live dashboard, the drag preview, the share
/// export, and the height estimate, so they cannot drift apart.
enum MeterTileLayout {
    struct Grid<Item> {
        let tiles: [Item]
        /// The columns in one row of the grid.
        let columns: Int

        /// The tiles sliced into rows of `columns`.
        var rows: [[Item]] {
            stride(from: 0, to: tiles.count, by: columns).map {
                Array(tiles[$0..<min($0 + columns, tiles.count)])
            }
        }
    }

    enum Segment<Item> {
        case grid(Grid<Item>)
        case row(Item)
    }

    static let columnSpacing: CGFloat = 10
    static let rowSpacing: CGFloat = 10
    static let horizontalPadding: CGFloat = 14
    static let topPadding: CGFloat = 7
    static let bottomPadding: CGFloat = 9
    static let barPadding: CGFloat = 3
    static let tileLineSpacing: CGFloat = 1
    static let separatorRowPadding: CGFloat = 4
    static let separatorRowHeight: CGFloat = 1 + separatorRowPadding * 2
    /// Maximum tiles per row in the 320pt popover.
    static let maxColumns = 3

    /// Columns for a grid of limits. Up to three share a row; four sit two by two rather than
    /// leaving one alone on a second row; more wrap in threes.
    static func columns(forLimits count: Int) -> Int {
        count == 4 ? 2 : min(max(count, 1), maxColumns)
    }

    /// The column count every card of a provider shares when it has enough limits to fill those
    /// columns, so sibling accounts align. Accounts with fewer tiles than the shared count fill the
    /// card width (`min(limitColumns, grid.count)`) rather than leaving empty trailing slots.
    static func limitColumnsByFamily(_ cards: [(family: String, limits: Int)]) -> [String: Int] {
        Dictionary(grouping: cards.filter { $0.limits > 0 }, by: \.family).mapValues { accounts in
            accounts.map { columns(forLimits: $0.limits) }.max() ?? 1
        }
    }

    /// - Parameters:
    ///   - limitColumns: the provider's shared column count for its limits; `nil` uses the grid's
    ///     own (`columns(forLimits:)`).
    ///   - hasOtherData: true when the other side of the card's divider already has live data, so
    ///     no-data limits on this side are omitted too rather than rendering blank tiles.
    static func segments<Item>(
        _ items: [Item],
        data: (Item) -> WidgetData,
        limitColumns: Int? = nil,
        hasOtherData: Bool = false
    ) -> [Segment<Item>] {
        // A limit with nothing to report holds no place while the card has something to show.
        let hasData = hasOtherData || items.contains { data($0).hasData }
        let visible = items.filter { !(hasData && data($0).isLimitTile && !data($0).hasData) }

        var segments: [Segment<Item>] = []
        var grid: [Item] = []
        func flush() {
            guard !grid.isEmpty else { return }
            let columns = min(limitColumns ?? columns(forLimits: grid.count), grid.count)
            segments.append(.grid(Grid(tiles: grid, columns: columns)))
            grid = []
        }
        for item in visible {
            if data(item).isLimitTile {
                grid.append(item)
            } else {
                flush()
                segments.append(.row(item))
            }
        }
        flush()
        return segments
    }

    /// The size of a card's largest limit grid — what `limitColumnsByFamily` compares across a
    /// provider's accounts. Zero when the card has none.
    static func limitGridSize<Item>(_ segments: [Segment<Item>]) -> Int {
        segments.map { segment in
            if case .grid(let grid) = segment { grid.tiles.count } else { 0 }
        }.max() ?? 0
    }

    /// Direct single-pass equivalent of `limitGridSize(segments(items, data:))` without allocating
    /// intermediate segment or grid arrays.
    static func limitGridSize<Item>(_ items: [Item], data: (Item) -> WidgetData) -> Int {
        let hasData = items.contains { data($0).hasData }
        var maxRun = 0
        var run = 0
        for item in items {
            let itemData = data(item)
            if hasData && itemData.isLimitTile && !itemData.hasData { continue }
            if itemData.isLimitTile {
                run += 1
                if run > maxRun { maxRun = run }
            } else {
                run = 0
            }
        }
        return maxRun
    }
}
