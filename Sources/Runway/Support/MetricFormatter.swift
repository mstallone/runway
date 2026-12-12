import Foundation

/// The single place a number becomes display text. Every surface — popover rows, the menu-bar strip,
/// and hover details — formats through here, so a value can never read one way in the tray and another
/// in the popover, and there is exactly one definition of "compact" (12.9K / 3.4M / 1.2B).
enum MetricFormatter {
    /// Three surfaces, three needs:
    /// - `.tray` — the menu-bar strip: shortest. Whole dollars under $1,000, abbreviated above; counts abbreviated.
    /// - `.row` — the popover row: abbreviated like the tray, but money keeps cents / two decimals ("$2.06K", "$40.76").
    /// - `.full` — tooltips and bounded headlines: every digit, grouped ("$2,059.07", "56,904,995").
    enum Style {
        case tray
        case row
        case full
    }

    /// Pinned to en_US so USD-denominated values render identically regardless of system locale, which
    /// matches the menu bar's long-standing behavior.
    private static let locale = Locale(identifier: "en_US")

    /// A bare number in the given kind and style (no unit label).
    static func number(_ value: Double, kind: MetricKind, style: Style, currencyCode: String? = nil) -> String {
        switch kind {
        case .percent:
            // Percent is a bounded 0...100 domain, so clamp defensively: a bad sample (a provider
            // reporting a negative or >100 utilization) can never print "-5%" or "105%" on any
            // surface that formats through here. Over-limit is conveyed by the meter's spent state
            // and color (see `WidgetData.meterState`), not by an out-of-range headline number.
            return "\(Int(ProviderParse.clampPercent(value).rounded()))%"
        case .dollars:
            let code = currencyCode ?? "USD"
            let symbol = code == "USD"
                ? "$"
                : (Locale(identifier: "en_US@currency=\(code)").currencySymbol ?? code)
            // Tray and row abbreviate four figures and up ("$1.2M", "$2.1K") so neither carries
            // "$2,059.07"; the full form (tooltips/headlines) always keeps grouped cents.
            if abs(value) >= 1000, style != .full {
                return symbol + value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
            }
            switch style {
            case .tray:
                // Shortest below $1k: whole units ("$130", "€130").
                return symbol + value.formatted(.number.precision(.fractionLength(0)).locale(locale))
            case .row, .full:
                // Full minor units below $1k; the row's token-count neighbor stays readable.
                return Formatters.currency(value, fractionDigits: 2, currencyCode: code)
            }
        case .count:
            // Tray and row abbreviate at the thousands (token counts run into the billions); the full
            // form keeps every digit for the tooltip. Below 1,000 keeps up to one decimal either way, so
            // a fractional balance (e.g. 820.6) survives.
            if style != .full, abs(value) >= 1000 {
                return value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
            }
            return value.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
        }
    }

    /// A value with its unit label appended, e.g. "772 credits". Token, dollar, and percent values
    /// carry no label and render bare ("56.9M", "$4.08", "95%") — those rows show no unit, by design.
    static func string(for value: MetricValue, style: Style) -> String {
        let text = number(value.number, kind: value.kind, style: style, currencyCode: value.currencyCode)
        guard let label = value.label, !label.isEmpty else { return text }
        if value.kind == .count, text == "1", ["credits", "tokens", "resets"].contains(label) {
            return "1 \(label.dropLast())"
        }
        return "\(text) \(label)"
    }

    static func compactTokens(_ count: Double) -> String {
        string(for: MetricValue(number: count, kind: .count, label: "tokens"), style: .row)
    }

    /// Dollars per million tokens for legends and tooltips — dollar formatting plus a fixed `/MTok`
    /// suffix so those one-line surfaces never drift.
    static func costPerMtok(_ value: Double, style: Style) -> String {
        number(value, kind: .dollars, style: style) + "/MTok"
    }

    /// A Total Spend amount on one line, for the legend, tooltips, and the share card: dollars,
    /// a token count, or a `/MTok` rate depending on the metric.
    static func totalSpend(_ value: Double, metric: TotalSpendMetric, style: Style) -> String {
        switch metric {
        case .cost: number(value, kind: .dollars, style: style)
        case .tokens: number(value, kind: .count, style: style)
        case .costPerMtok: costPerMtok(value, style: style)
        }
    }

    /// The short headline figure on a Total Spend period tile. Three tiles share the card's width,
    /// so the Cost/MTok rate drops its `/MTok` suffix here — the header's metric menu names the unit.
    static func totalSpendTile(_ value: Double, metric: TotalSpendMetric) -> String {
        switch metric {
        case .cost, .costPerMtok: number(value, kind: .dollars, style: .row)
        case .tokens: number(value, kind: .count, style: .row)
        }
    }
}
