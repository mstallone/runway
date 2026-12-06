import AppKit
import SwiftUI

/// Cross-provider Total Spend dashboard section backed by `TotalSpendAggregator`. Splits data
/// aggregation (here) from interactive UI state (`TotalSpendCardBody`) so switching periods,
/// metrics, layouts, collapsing, or expanding provider rows never re-aggregates `dataStore.snapshots`.
struct TotalSpendCard: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(AppContainer.self) private var container
    @Environment(\.colorScheme) private var colorScheme

    /// Everything the three period aggregations share, built once when snapshots or providers change.
    private struct AggregationInputs {
        var providers: [Provider]
        var snapshots: [String: ProviderSnapshot]
        var titles: [String: String]
        var localProviderNames: [String]
    }

    private var aggregationInputs: AggregationInputs {
        let localProviders = layout.spendCapableProviders
        let localProviderNames = localProviders.map { container.displayName(for: $0) }
        // Accounts that live only on other Macs (synced, no card here) count toward the total and
        // join their provider's line as one more account ("claude@ab12cd34") — the number should
        // be the whole truth even when a login isn't set up on this machine.
        var aggregatedProviders = localProviders
        var aggregatedSnapshots = dataStore.snapshots
        for entry in dataStore.remoteOnlySpend {
            aggregatedProviders.append(entry.provider)
            aggregatedSnapshots[entry.provider.id] = entry.snapshot
        }
        // Resolve titles once with registry access so the legend and share export reflect live renames.
        let titles = Dictionary(
            aggregatedProviders.map { ($0.id, container.displayName(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        return AggregationInputs(
            providers: aggregatedProviders,
            snapshots: aggregatedSnapshots,
            titles: titles,
            localProviderNames: localProviderNames
        )
    }

    var body: some View {
        let inputs = aggregationInputs
        let totals = TotalSpendPeriod.allCases.map { period in
            TotalSpendAggregator.total(
                for: period,
                providers: inputs.providers,
                snapshots: inputs.snapshots,
                title: { inputs.titles[$0.id] ?? $0.displayName }
            )
        }
        TotalSpendCardBody(
            totals: totals,
            localProviderNames: inputs.localProviderNames,
            layout: layout,
            colorScheme: colorScheme
        )
    }
}

/// Interactive body of `TotalSpendCard`, isolated from `WidgetDataStore` observation so period,
/// metric, layout, collapse, expand, and geometry probe changes never trigger re-aggregation.
private struct TotalSpendCardBody: View {
    let totals: [TotalSpend]
    let localProviderNames: [String]
    let layout: LayoutStore
    let colorScheme: ColorScheme

    /// The selected period, metric (Cost / Cost/MTok / Tokens), and collapsed flag survive popover
    /// closes and relaunches, like the meter-style toggles. They are `@State` seeded from and
    /// written back to `UserDefaults` rather than `@AppStorage`: an `@AppStorage` write reaches the
    /// view through a defaults observer outside the caller's `withAnimation`, so the card would
    /// snap to its new height while the panel around it animated.
    @State private var period = UserDefaults.standard.enumValue(
        forKey: Self.periodKey, default: TotalSpendPeriod.today
    )
    @State private var metric = UserDefaults.standard.enumValue(
        forKey: Self.metricKey, default: TotalSpendMetric.tokens
    )
    /// Whether the tiled styles are folded down to the period tiles alone.
    @State private var isCollapsed = UserDefaults.standard.bool(forKey: Self.collapsedKey)

    private static let headerToContentSpacing: CGFloat = 8

    private static let periodKey = "runway.totalSpend.period"
    private static let metricKey = "runway.totalSpend.metric"
    private static let collapsedKey = "runway.totalSpend.collapsed"
    /// Table, Bar, or Pie — chosen in Settings → Appearance → Dashboard.
    @AppStorage(TotalSpendLayout.key) private var layoutStyle = TotalSpendLayout.fallback
    /// Providers whose accounts are listed. Session state: closing the popover collapses them.
    @State private var expandedFamilies: Set<String> = []
    @Environment(\.popoverIsVisible) private var popoverIsVisible
    @Environment(\.popoverSurfaceTreatment) private var surfaceTreatment
    /// One legend line's measured height (see `rowHeightProbe`); the seed is the usual 11pt line.
    @State private var rowHeight: CGFloat = 14
    /// The period tiles' measured height: where the joined tab meets its panel.
    @State private var tilesHeight: CGFloat = 46
    private let density = DensitySetting.compact

    private var projections: [TotalSpendProjection] {
        totals.map { $0.projection(for: metric) }
    }

    var body: some View {
        let projections = self.projections
        // The outlined surface needs more air than a filled provider card: without it the line
        // crowds the header above and the next provider's header below.
        VStack(alignment: .leading, spacing: Self.headerToContentSpacing) {
            header(projections: projections)
            content(projections: projections)
        }
    }

    // MARK: - Header

    /// Section header matching the provider headers' scale and horizontal inset: the section name
    /// and scope info icon leading, the metric menu trailing where a provider header shows its plan.
    private func header(projections: [TotalSpendProjection]) -> some View {
        HStack(spacing: 5) {
            Text("Total Spend")
                .font(.system(size: density.headerPointSize, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .hoverTooltip(infoTooltip(projections: projections))
            Spacer(minLength: 8)
            metricMenu
        }
        .padding(.leading, Theme.cardCornerRadius)
        .padding(.trailing, Theme.cardCornerRadius)
        .padding(.vertical, 2)
    }

    /// The metric switch, in the supporting style of a provider header's plan name. A real
    /// `NSMenu` via `NativeMenuButton`, not a SwiftUI `Menu`: the SwiftUI popup could open at a
    /// stale width and middle-truncate "Cost/MTok".
    private var metricMenu: some View {
        NativeMenuButton(
            accessibilityLabel: "Total Spend Metric",
            accessibilityValue: metric.title
        ) {
            let metricItems: [NSMenuItem] = TotalSpendMetric.allCases.map { option in
                let item = ClosureMenuItem(title: option.title) {
                    // The row count can change with the metric; the panel follows the measured
                    // change on the same spring.
                    withAnimation(Motion.spring) { metric = option }
                    UserDefaults.standard.set(option.rawValue, forKey: Self.metricKey)
                }
                item.state = option == metric ? .on : .off
                return item
            }
            return metricItems + [.separator(), viewMenuItem]
        } label: {
            HStack(spacing: 3) {
                Text(metric.title)
                    .font(.system(size: density.supportingPointSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// The **View** submenu under the metrics: the same Pie / Bar / Table choice as Settings'
    /// **Total Spend Style**, reachable from the card itself. Both write the one stored setting.
    private var viewMenuItem: NSMenuItem {
        let submenu = NSMenu()
        for option in TotalSpendLayout.allCases {
            let item = ClosureMenuItem(title: option.label) {
                layoutStyle = option
            }
            item.state = option == layoutStyle ? .on : .off
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// Names the providers actually feeding the total — the enabled spend-capable set — instead of a
    /// hardcoded list, so disabling a provider (or a new spend provider shipping) can't make the
    /// tooltip lie about what the total reflects.
    private func infoTooltip(projections: [TotalSpendProjection]) -> String {
        TotalSpendInfo.tooltip(
            providerNames: localProviderNames,
            metric: metric,
            isEstimated: projections.contains(where: \.isEstimated)
        )
    }

    /// Copies the whole grid in Table layout, otherwise the selected period's breakdown in the
    /// current style — also when the card is folded down to its tiles.
    private func shareScreenshot() {
        let selectedIndex = TotalSpendPeriod.allCases.firstIndex(of: period) ?? 0
        guard totals.indices.contains(selectedIndex) else { return }
        ShareCardRenderer.shareTotalSpend(
            total: totals[selectedIndex],
            metric: metric,
            style: layoutStyle == .pie ? .ring : .bar,
            table: layoutStyle == .table
                ? TotalSpendTable.make(projections: projections, metric: metric)
                : nil,
            appearance: colorScheme,
            layout: layout
        )
    }

    // MARK: - Content

    @ViewBuilder
    private func content(projections: [TotalSpendProjection]) -> some View {
        Group {
            switch layoutStyle {
            case .table:
                let table = TotalSpendTable.make(projections: projections, metric: metric)
                Group {
                    if table.isEmpty {
                        emptyState
                    } else {
                        TotalSpendTableView(table: table, expanded: expandedBinding(projections))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .background {
                    Theme.cardShape.fill(legibilityBacking)
                    Theme.cardShape.strokeBorder(.separator, lineWidth: 1)
                }
            case .bar, .pie:
                tiledContent(projections: projections)
            }
        }
        .background { rowHeightProbe }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Share Screenshot") {
                shareScreenshot()
            }
        }
        // Closing the popover collapses every open provider card; opened providers here follow.
        .onChange(of: popoverIsVisible) { _, isVisible in
            if !isVisible { expandedFamilies = [] }
        }
    }

    @ViewBuilder
    private func tiledContent(projections: [TotalSpendProjection]) -> some View {
        let selected = projections[TotalSpendPeriod.allCases.firstIndex(of: period) ?? 0]
        VStack(spacing: 0) {
            TotalSpendPeriodTiles(projections: projections, selection: isCollapsed ? nil : period) { candidate in
                // Clicking the selected tile again folds the card down to the headline; any tile
                // opens it back up on that period.
                let collapses = !isCollapsed && candidate == period
                // Opening from the headline lands on the clicked period already in place: the
                // joined tab and breakdown switch with no animation, so only the reveal moves.
                if isCollapsed {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { period = candidate }
                }
                animate(projections, period: candidate, collapsed: collapses) {
                    if !collapses { period = candidate }
                    isCollapsed = collapses
                }
                UserDefaults.standard.set(period.rawValue, forKey: Self.periodKey)
                UserDefaults.standard.set(isCollapsed, forKey: Self.collapsedKey)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                tilesHeight = height
            }
            Group {
                if selected.isEmpty {
                    emptyState
                } else {
                    TotalSpendBreakdown(
                        projection: selected,
                        style: layoutStyle == .pie ? .ring : .bar,
                        expanded: expandedBinding(projections)
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, TotalSpendCardHeight.tilesToBreakdownSpacing)
            .padding(.bottom, TotalSpendCardHeight.breakdownBottomPadding)
            .accordionReveal(!isCollapsed)
        }
        .frame(maxWidth: .infinity)
        // One surface for the selected tile and its breakdown. It fades with the breakdown: folded
        // down to the headline, the three totals sit bare on the popover.
        .background {
            // The joined shape as an outline with no fill, so the section can't be mistaken for a
            // provider card. Inset half a point so the 1pt line sits inside the card's bounds and
            // lines up with the provider cards' edges.
            let surface = JoinedTabShape(
                tabPosition: Double(TotalSpendPeriod.allCases.firstIndex(of: period) ?? 0),
                tabCount: TotalSpendPeriod.allCases.count,
                tabSpacing: TotalSpendPeriodTiles.spacing,
                tabHeight: tilesHeight - 0.5
            )
            ZStack {
                surface.fill(legibilityBacking)
                surface.stroke(.separator, lineWidth: 1)
            }
            .padding(0.5)
            .opacity(isCollapsed ? 0 : 1)
        }
    }

    /// Clear on the opaque popover, where the outline alone is the surface. Under the translucent
    /// treatment the tray is see-through, so the section takes the same frosted material the
    /// provider cards carry to keep its text legible over whatever shows behind the window.
    private var legibilityBacking: AnyShapeStyle {
        switch surfaceTreatment {
        case .opaque: AnyShapeStyle(.clear)
        case .translucent: AnyShapeStyle(.regularMaterial)
        }
    }

    // MARK: - Height Changes

    /// Every change to the card's height goes through here, the way a provider card's caret works:
    /// one `withAnimation` so the card, the provider cards below it, and the panel edge all move on
    /// the same spring, with the panel retargeted in that transaction by the height the change adds
    /// or removes. Animating only the card's interior instead lets everything below jump to its new
    /// place while the rows are still fading, so they overlap.
    private func animate(
        _ projections: [TotalSpendProjection],
        period newPeriod: TotalSpendPeriod? = nil,
        collapsed newCollapsed: Bool? = nil,
        expanded newExpanded: Set<String>? = nil,
        _ change: () -> Void
    ) {
        func height(period: TotalSpendPeriod, collapsed: Bool, expanded: Set<String>) -> CGFloat {
            TotalSpendCardHeight.variable(
                layout: layoutStyle,
                projections: projections,
                period: period,
                collapsed: collapsed,
                expanded: expanded,
                rowHeight: rowHeight
            )
        }
        let before = height(period: period, collapsed: isCollapsed, expanded: expandedFamilies)
        let after = height(
            period: newPeriod ?? period,
            collapsed: newCollapsed ?? isCollapsed,
            expanded: newExpanded ?? expandedFamilies
        )
        withAnimation(Motion.spring) {
            if abs(after - before) > 0.5 {
                MenuBarPopover.coAnimateHeightDelta?(after - before)
            }
            change()
        }
    }

    /// The breakdown and table toggle providers through this, so opening one animates like every
    /// other height change.
    private func expandedBinding(_ projections: [TotalSpendProjection]) -> Binding<Set<String>> {
        Binding(
            get: { expandedFamilies },
            set: { newValue in
                animate(projections, expanded: newValue) { expandedFamilies = newValue }
            }
        )
    }

    /// Measures one legend line at the supporting size, so the height math tracks the real font
    /// metrics instead of a guessed constant.
    private var rowHeightProbe: some View {
        Text("0")
            .font(.system(size: density.supportingPointSize))
            .hidden()
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                if height > 0 { rowHeight = height }
            }
            .accessibilityHidden(true)
    }

    /// A metric/period combination with nothing to show mirrors the spend tiles' "No data" rule —
    /// never a fabricated zero breakdown.
    private var emptyState: some View {
        Text(metric.emptyMessage)
            .font(.system(size: density.supportingPointSize))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TotalSpendCardHeight.emptyStatePadding)
    }
}

/// Stable per-provider brand colors for the Total Spend chart, legend, and share card. Keyed by
/// provider ID so colors remain consistent across period switches, sorts, and launches; monochrome
/// brands use dynamic light/dark shades to stay legible and distinct on both appearances.
enum TotalSpendPalette {
    private static let byProviderID: [String: Color] = [
        "claude": hex(0xDE7356),                             // Claude terracotta
        "codex": hex(0x10A37F),                              // OpenAI green (#10A37F)
        "cursor": dynamic(light: 0x13120A, dark: 0xF5F5F7),  // brand black (#13120A), flipped near-white in dark mode
        "grok": dynamic(light: 0x8E8E93, dark: 0x98989D),    // brand black, offset to gray next to Cursor
        "opencode": dynamic(light: 0x6E6E73, dark: 0xAEAEB2),  // OpenCode — grayscale brand, medium gray
        "openrouter": hex(0x6467F2),                         // OpenRouter indigo
        "antigravity": hex(0x4285F4),                        // Google blue
        "copilot": hex(0xA855F7),                            // Copilot purple
        "amp": hex(0xF34E3F),
        "factory": dynamic(light: 0x48484A, dark: 0xC7C7CC),
        "kimi": hex(0x0A66FF),
        "minimax": hex(0xF5433C),
        "zai": dynamic(light: 0x2D2D2D, dark: 0xD1D1D6)
    ]

    /// Deterministic backstop hues for a provider that ships without a palette entry — keyed off the
    /// provider ID (not rank), so the color holds steady across periods and launches.
    private static let fallback: [Color] = [
        hex(0x34C759), hex(0x5856D6), hex(0xFF2D55), hex(0xA2845E)
    ]

    static func color(for providerID: String) -> Color {
        if let brand = byProviderID[providerID] { return brand }
        let stableHash = providerID.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return fallback[stableHash % fallback.count]
    }

    private static func hex(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// A light/dark-adaptive color, for brands whose mark is pure black — invisible on a dark card
    /// unless flipped.
    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}
