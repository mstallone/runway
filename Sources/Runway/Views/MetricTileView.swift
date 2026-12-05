import SwiftUI

/// One tile in a card's grid. Every tile is the same four lines — name, reading, bar, reset — so
/// every account of a provider shares one fixed shape and height:
/// - the title sits cleanly on line 1;
/// - the reading leads line 2 (turning red when spent), with a quiet trailing flame and run-out
///   time ("🔥 Out in 4h") on burning-fast limits so both timings stay visible with no extra height;
/// - the bar's color is the pace verdict, with the even-pace tick as its one comparison mark;
/// - line 4 always shows the labeled reset ("Resets in 2h 15m").
/// Projections and complementary time formats live in the hover card (`TileDetailView`), and only
/// when it adds something the tile does not already show.
struct MetricTileView: View {
    let data: WidgetData
    private let density = DensitySetting.compact
    /// The popover's shared 30s clock (see `WidgetRowView`); `nil` in one-shot renders.
    @Environment(DashboardClock.self) private var clock: DashboardClock?

    /// The tile's three font sizes: the reading, the name, and the time under the bar.
    static let readingSize: CGFloat = 13
    static let nameSize: CGFloat = 11
    static let timeSize: CGFloat = 10

    var body: some View {
        // Dated tiles re-render on the clock's tick so countdowns and pace stay live.
        let _ = data.resetsAt != nil ? clock?.halfMinute : nil
        let state = data.meterState()
        let parts = data.limitReading
        VStack(alignment: .leading, spacing: MeterTileLayout.tileLineSpacing) {
            Text(data.title)
                .font(.system(size: Self.nameSize))
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.82)
            reading(parts.value, word: parts.word, isSpent: state == .spent, runOut: data.tileRunOut(for: state))
            MeterBar(data: data, state: state, height: density.meterHeight)
                .padding(.vertical, MeterTileLayout.barPadding)
            timeLine
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        // One stop for VoiceOver, reading the tile as a sentence.
        .accessibilityElement(children: .combine)
        // One hover for the whole tile, saying only what its lines do not. It rides the app's
        // tooltip panel, so it appears in place with no animation and never takes a click.
        .contentShape(Rectangle())
        .hoverDetail(data.tileDetail(for: state))
    }

    private func reading(
        _ value: String,
        word: String?,
        isSpent: Bool,
        runOut: WidgetData.TileRunOut?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: Self.readingSize, weight: .semibold))
                    .foregroundStyle(isSpent ? Theme.meterFill(.critical) : AnyShapeStyle(.primary))
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.82)
                if let word {
                    Text(word)
                        .font(.system(size: Self.timeSize))
                        .foregroundStyle(.secondary)
                        .minimumScaleFactor(0.85)
                }
            }
            .layoutPriority(1)
            if let runOut {
                Spacer(minLength: 4)
                runOutBadge(runOut)
            }
        }
    }

    /// Trailing run-out cue beside the reading on a burning-fast limit: degrades cleanly from
    /// "🔥 Out in 4h" (wide tiles) to "🔥 4d 12h" (2-column tiles) to just the flame on tight
    /// 3-column tiles, never adding vertical height or crowding the title.
    private func runOutBadge(_ runOut: WidgetData.TileRunOut) -> some View {
        ViewThatFits(in: .horizontal) {
            runOutLabel(runOut.full)
            runOutLabel(runOut.compact)
            runOutFlame
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(runOut.spoken)
    }

    private func runOutLabel(_ text: String) -> some View {
        HStack(spacing: 2) {
            runOutFlame
            Text(text)
                .font(.system(size: Self.timeSize, weight: .medium))
                .foregroundStyle(Theme.meterFill(.critical))
                .monospacedDigit()
        }
        .fixedSize()
    }

    private var runOutFlame: some View {
        Image(systemName: "flame.fill")
            .font(.system(size: Self.timeSize - 1))
            .foregroundStyle(Theme.meterFill(.critical))
    }

    /// The time under the bar: always the reset ("Resets in 2h 15m") or status ("Not started").
    /// Drops the "Resets" prefix on narrow columns via `ViewThatFits` rather than scaling the font
    /// down, so every tile across a row keeps the exact same font size. An empty line still holds
    /// its place so every tile in a row shares the same height.
    private var timeLine: some View {
        let time = data.tileTimeLabel()
        return Group {
            if let time, let compact = time.compact {
                ViewThatFits(in: .horizontal) {
                    timeText(time.full).fixedSize()
                    timeText(compact)
                }
            } else {
                timeText(time?.full ?? " ")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(data.boundedTrailingText() ?? "")
    }

    private func timeText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Self.timeSize))
            .foregroundStyle(.secondary)
    }
}

/// A tile's hover detail: only the facts the tile does not print, in the dashboard's own 11pt
/// row hierarchy (quiet secondary labels, medium monospaced values), sized snugly to its content.
/// Shown in the tooltip panel (see `hoverDetail`).
struct TileDetailView: View {
    let detail: WidgetData.TileDetail

    private let density = DensitySetting.compact

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !detail.rows.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    ForEach(detail.rows, id: \.label) { row in
                        GridRow {
                            Text(row.label)
                                .foregroundStyle(.secondary)
                            Text(row.value)
                                .foregroundStyle(.primary)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
                .fixedSize()
            }
            if let note = detail.note {
                Text(note)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: density.supportingPointSize))
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
    }
}

/// A tile's detail card styled to match Runway's outlined dashboard surfaces: the same opaque
/// page fill (`Theme.traySurface`), 10pt continuous corners, and 1pt `.separator` hairline.
struct TileDetailBubble: View {
    let detail: WidgetData.TileDetail

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        TileDetailView(detail: detail)
            .background { shape.fill(Theme.traySurface) }
            .overlay { shape.strokeBorder(.separator, lineWidth: 1) }
    }
}

/// Inset hairline rule shared by grouped account boundaries and open-card expand dividers.
/// Grouped multi-account cards pass `isDashed: true` for their On Demand separator so solid
/// hairlines only separate accounts.
struct CardDivider: View {
    var verticalPadding: CGFloat = 2
    var isDashed = false

    var body: some View {
        Group {
            if isDashed {
                HorizontalRule()
                    .stroke(.separator, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            } else {
                Rectangle()
                    .fill(.separator)
            }
        }
        .frame(height: 1)
        .padding(.horizontal, MeterTileLayout.horizontalPadding)
        .padding(.vertical, verticalPadding)
    }
}

private struct HorizontalRule: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// A card's grid of tiles (see `MeterTileLayout.Grid`). The caller builds each tile so the live
/// list can hang its context menu and reorder frame on it.
struct MetricTileGrid<Item, ID: Hashable, Tile: View>: View {
    let grid: MeterTileLayout.Grid<Item>
    /// Identifies a tile by what it shows, not where it sits: when a tile leaves the grid the
    /// ones after it move up a slot, and a view keyed by slot would keep its place (and its
    /// recorded reorder frame) while silently showing a different metric.
    let id: KeyPath<Item, ID>
    @ViewBuilder var tile: (Item) -> Tile

    var body: some View {
        VStack(alignment: .leading, spacing: MeterTileLayout.rowSpacing) {
            ForEach(Array(grid.rows.enumerated()), id: \.offset) { _, row in
                TileRow(columns: grid.columns, spacing: MeterTileLayout.columnSpacing) {
                    ForEach(row, id: id) { item in
                        tile(item)
                    }
                }
            }
        }
        .padding(.horizontal, MeterTileLayout.horizontalPadding)
        .padding(.top, MeterTileLayout.topPadding)
        .padding(.bottom, MeterTileLayout.bottomPadding)
    }
}

/// Lays its children left to right across a fixed number of equal columns. A short last row
/// leaves the trailing columns empty so its tiles keep the exact width of the rows above.
struct TileRow: Layout {
    let columns: Int
    let spacing: CGFloat

    private func columnWidth(in total: CGFloat) -> CGFloat {
        (total - spacing * CGFloat(columns - 1)) / CGFloat(columns)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? idealWidth(of: subviews)
        let width = columnWidth(in: total)
        let height = subviews.map { subview in
            subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }.max() ?? 0
        return CGSize(width: total, height: height)
    }

    /// With no width proposed (an ideal-size query), every column takes the widest tile's ideal width.
    private func idealWidth(of subviews: Subviews) -> CGFloat {
        let column = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return column * CGFloat(columns) + spacing * CGFloat(columns - 1)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = columnWidth(in: bounds.width)
        var x = bounds.minX
        for subview in subviews {
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: nil))
            x += width + spacing
        }
    }
}

/// A card's rows outside the live list (the drag preview and the share export): the same tiles,
/// rows and divider, with no toggles, menus, or gestures.
struct StaticMetricRows: View {
    let rows: [WidgetData]
    /// Where the On Demand rows begin, when the card is open. The divider goes there, and it is a
    /// hard boundary for tiles and for text-row condensing, as on the live card.
    var expandBoundaryIndex: Int?
    /// The provider's shared column count for the Always Visible limits (see
    /// `MeterTileLayout.limitColumnsByFamily`).
    var limitColumns: Int?
    /// Grouped multi-account cards draw the On Demand divider dashed so solid hairlines only
    /// separate accounts.
    var dashedExpandedDivider = false

    var body: some View {
        let split = expandBoundaryIndex ?? rows.count
        let hasAnyData = rows.contains(where: \.hasData)
        side(Array(rows[..<split]), limitColumns: limitColumns, hasOtherData: hasAnyData)
        if split < rows.count {
            CardDivider(verticalPadding: MeterTileLayout.separatorRowPadding, isDashed: dashedExpandedDivider)
            side(Array(rows[split...]), limitColumns: nil, hasOtherData: hasAnyData)
        }
    }

    private func side(_ rows: [WidgetData], limitColumns: Int?, hasOtherData: Bool) -> some View {
        let condensed = WidgetData.condensedTextRowOffsets(in: rows)
        let segments = MeterTileLayout.segments(
            Array(rows.enumerated()),
            data: \.element,
            limitColumns: limitColumns,
            hasOtherData: hasOtherData
        )
        return ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
            switch segment {
            case .grid(let grid):
                MetricTileGrid(grid: grid, id: \.offset) { MetricTileView(data: $0.element) }
            case .row(let row):
                WidgetRowView(data: row.element, condensedTop: condensed.contains(row.offset))
            }
        }
    }
}

/// The capsule meter — the Tahoe-era level-indicator form (capsule, full-height leading-anchored
/// fill). Deliberately NOT the native linear `Gauge`/`ProgressView`, which Tahoe left as the thin
/// legacy bar. The fill is a flat **system color** carrying the pace verdict (blue = well within
/// limits, yellow = projected to land inside the last 10%, red = projected to run out;
/// `Theme.meterFill` / `MeterState.severity`); empty and colorless without data. A thin tick marks
/// the even-pace line — where usage would sit if it burned evenly across the reset window — on
/// yellow and red bars always, and on blue when "always show pacing" is on. The tick rides in an
/// overlay so it pokes out top and bottom without changing the bar's height.
struct MeterBar: View {
    let data: WidgetData
    let state: WidgetData.MeterState
    let height: CGFloat

    /// Party easter egg: fill meter bars with the party gradient instead of the severity color.
    @Environment(\.popoverPartyMode) private var partyMode

    private static let paceTickWidth: CGFloat = 2
    /// How much taller than the bar the tick is, so it pokes out slightly above and below.
    private static let paceTickOverhang: CGFloat = 4

    var body: some View {
        let tick = data.paceTick(for: state)
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                // Semantic quaternary fill (not an opacity-faded color) so the track stays vibrant
                // on glass and adapts to Increase Contrast / Reduce Transparency.
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(partyMode ? PartyMode.meterFill : fill)
                    .frame(width: fillWidth(track: proxy.size.width))
            }
            .overlay(alignment: .leading) {
                if let tick {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary.opacity(0.55))
                        .frame(width: Self.paceTickWidth, height: height + Self.paceTickOverhang)
                        .offset(x: paceTickOffset(track: proxy.size.width, fraction: tick))
                }
            }
        }
        .frame(height: height)
        .animation(Motion.spring, value: data.fraction)
        .accessibilityHidden(true)
    }

    private var fill: AnyShapeStyle {
        state.severity.map(Theme.meterFill) ?? AnyShapeStyle(Color.secondary)
    }

    /// Leading offset that centers the tick on its fraction, clamped so the tick never pokes past
    /// either rounded end of the track.
    private func paceTickOffset(track: CGFloat, fraction: Double) -> CGFloat {
        let centered = track * fraction - Self.paceTickWidth / 2
        return min(max(centered, 0), max(track - Self.paceTickWidth, 0))
    }

    /// Fill width with a minimum-visible rule: any non-zero fraction renders at least a full circle
    /// (width = bar height) so 1–2% never squashes into an invisible sliver.
    private func fillWidth(track: CGFloat) -> CGFloat {
        guard data.hasData, data.fraction > 0 else { return 0 }
        return max(height, track * data.fraction)
    }
}
