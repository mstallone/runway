import Foundation

/// Resolved, ordered, capped data for the menu-bar strip, built from the pinned metrics and their live
/// values. The renderers consume this: `groups` drives the Text style (one segment per pinned provider,
/// each with its 1–2 pinned metrics), `bars` drives the Bars style (the first four bounded metrics — any
/// with a fill, not just percentages — in order). `isEmpty` means render the plain app icon.
struct MenuBarContent: Equatable {
    /// One resolved pinned metric.
    struct Metric: Equatable {
        let id: String          // descriptor id
        let label: String       // metric label, e.g. "Session" (shown when a provider has two metrics)
        let value: String       // tray display: a "%" for bounded metrics, the raw value (e.g. "$5.23") for unbounded, or the no-data marker
        let fraction: Double     // 0...1 fill, meaningful for bounded metrics (drives the bars)
        let isBounded: Bool      // has a limit → has a fill, so it can render as a bar
        let hasData: Bool
    }

    /// A provider and its pinned metrics, in order. One segment of the Text strip.
    struct Group: Equatable {
        let providerID: String
        let displayName: String
        let icon: IconSource
        let metrics: [Metric]
        var isExhausted: Bool = false
        var loginRequired: Bool = false
        var isDimmed: Bool { isExhausted || loginRequired }
    }

    /// Provider groups for the Text style, in Customize order. Dynamic: only metrics that currently
    /// have real data appear, and a provider whose pinned metrics all lack data drops out entirely
    /// (no orphan icon) — so the strip never renders "—" placeholders. An exhausted weekly
    /// allowance keeps an icon-only group, explicitly marked so renderers can dim it.
    let groups: [Group]
    /// Bounded metrics (those with a fill) for the Bars style, flattened in order and capped to four.
    let bars: [Metric]

    /// Nothing is pinned, every pinned provider is disabled, or no pinned metric has data yet — the
    /// menu bar falls back to the app icon.
    var isEmpty: Bool { groups.isEmpty }

    /// Whether two contents render identically under `style` — the strip cache's memo predicate.
    /// The Text style draws each metric's `value`/`label` but never its `fraction`. Comparing only
    /// what the style draws (plus the group text `accessibilityText` bakes into the cached image)
    /// keeps a refresh that nudged an underlying fraction behind an unchanged rounded value (still
    /// "41%") from paying a full re-render: N+1 `ImageRenderer` passes plus a per-pixel bounds scan.
    func isRenderEquivalent(to other: MenuBarContent, style: MenuBarStyle) -> Bool {
        // Both styles bake `accessibilityText` — group names, labels, values — into the image.
        guard groups.count == other.groups.count else { return false }
        let groupTextMatches = zip(groups, other.groups).allSatisfy { mine, theirs in
            mine.providerID == theirs.providerID
                && mine.displayName == theirs.displayName
                && mine.icon == theirs.icon
                && mine.isExhausted == theirs.isExhausted
                && mine.loginRequired == theirs.loginRequired
                && mine.metrics.count == theirs.metrics.count
                && zip(mine.metrics, theirs.metrics).allSatisfy { lhs, rhs in
                    lhs.id == rhs.id && lhs.label == rhs.label && lhs.value == rhs.value
                        && lhs.hasData == rhs.hasData
                }
        }
        guard groupTextMatches else { return false }
        switch style {
        case .text:
            return true
        case .bars:
            guard bars.count == other.bars.count else { return false }
            return zip(bars, other.bars).allSatisfy { lhs, rhs in
                lhs.id == rhs.id && lhs.fraction == rhs.fraction && lhs.hasData == rhs.hasData
            }
        }
    }

    /// VoiceOver summary for the rendered strip image, e.g.
    /// "Claude Session 41%, Weekly 12%; Cursor Credits $12".
    var accessibilityText: String {
        groups.map { group in
            if group.loginRequired { return "\(group.displayName) Login Required" }
            if group.isExhausted { return "\(group.displayName) Usage Exhausted" }
            let metrics = group.metrics.map { "\($0.label) \($0.value)" }.joined(separator: ", ")
            return "\(group.displayName) \(metrics)"
        }
        .joined(separator: "; ")
    }
}

@MainActor
enum MenuBarContentBuilder {
    /// Max bars rendered in compact Bars mode so the glyph stays legible at menu-bar size.
    static let maxBars = 4
    /// Max stacked values per provider in Text mode.
    static let maxMetricsPerGroup = 2

    /// Builds menu-bar content from ordered, enabled `pinnedGroups`. Drops no-data pins so the
    /// strip never shows placeholders (keeping exhausted or login-required providers as dimmed icons),
    /// and resolves human-facing titles for VoiceOver via `title`.
    static func build(
        groups: [ProviderMetrics],
        data: (WidgetDescriptor) -> WidgetData,
        title: (Provider) -> String = { $0.displayName },
        quotaDescriptors: (String) -> [WidgetDescriptor] = { _ in [] },
        loginRequired: (String) -> Bool = { _ in false }
    ) -> MenuBarContent {
        let resolvedGroups = groups.compactMap { group -> MenuBarContent.Group? in
            // Applicability can change after dormant pins were retained. Resolve live values first so
            // no-data pins consume no room, then reapply the renderer's two-row invariant without
            // destructively changing the user's saved preferences.
            let metrics = Array(
                group.metrics
                    .map { resolve($0, data($0)) }
                    .filter(\.hasData)
                    .prefix(maxMetricsPerGroup)
            )
            let needsLogin = loginRequired(group.provider.id)
            let exhausted = WeeklyQuotaVisibility.menuBarIsExhausted(
                descriptors: quotaDescriptors(group.provider.id) + group.metrics,
                pinned: group.metrics.filter { descriptor in metrics.contains { $0.id == descriptor.id } },
                data: data
            )
            guard !group.metrics.isEmpty, !metrics.isEmpty || needsLogin || exhausted else { return nil }
            return MenuBarContent.Group(
                providerID: group.provider.id,
                displayName: title(group.provider),
                icon: group.provider.icon,
                metrics: exhausted || needsLogin ? [] : metrics,
                isExhausted: exhausted,
                loginRequired: needsLogin
            )
        }
        // Bars show any *bounded* metric (it has a fill), not just percentages. Unbounded values (raw
        // spend/credits, no limit) have no fill and are dropped.
        let bars = resolvedGroups
            .flatMap(\.metrics)
            .filter(\.isBounded)
            .prefix(maxBars)
        return MenuBarContent(groups: resolvedGroups, bars: Array(bars))
    }

    private static func resolve(_ descriptor: WidgetDescriptor, _ data: WidgetData) -> MenuBarContent.Metric {
        MenuBarContent.Metric(
            id: descriptor.id,
            label: trayLabel(descriptor.metricLabel),
            value: data.menuBarValue,
            fraction: data.fraction,
            isBounded: data.isBounded,
            hasData: data.hasData
        )
    }

    /// Tray-only label shortening (the dashboard keeps the full names): the long time-window metrics
    /// collapse to a single letter so a two-metric stack stays narrow. Unknown labels pass through.
    private static func trayLabel(_ metricLabel: String) -> String {
        switch metricLabel.lowercased() {
        case "today": return "T"
        case "yesterday": return "Y"
        case "last 30 days": return "M"
        default: return metricLabel
        }
    }
}
