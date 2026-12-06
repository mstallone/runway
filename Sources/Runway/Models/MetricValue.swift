import Foundation

/// Raw measured number on an unbounded metric row, formatted at the display edge (`MetricFormatter`).
/// A row can carry multiple values (e.g., dollars and tokens) and widgets pick which to render via
/// `ValueSelection`.
struct MetricValue: Hashable, Sendable, Codable {
    /// The raw magnitude: USD for `.dollars`, 0...100 for `.percent`, an absolute count otherwise.
    var number: Double
    /// How this number prints ($ / % / plain count). Distinct per value within a row, which is what
    /// lets a widget pick "the dollars one" or "the count one" by kind.
    var kind: MetricKind
    /// Unit noun shown after the number ("tokens", "credits", "available"). `nil` renders the number
    /// bare — a dollar amount takes its trailing word from the widget (`unboundedValueWord`) instead.
    var label: String?
    /// True when the number is imputed locally rather than measured or billed — it drives the ⓘ note.
    /// Per value because a spend row's dollars are an estimate while its token count is real.
    var estimated: Bool
    /// ISO 4217 currency code for `.dollars` values billed in a non-USD currency (e.g. `"EUR"`).
    /// `nil` renders as USD.
    var currencyCode: String?

    init(
        number: Double,
        kind: MetricKind,
        label: String? = nil,
        estimated: Bool = false,
        currencyCode: String? = nil
    ) {
        self.number = number
        self.kind = kind
        self.label = label
        self.estimated = estimated
        self.currencyCode = currencyCode
    }
}

/// Which of a row's values a widget renders — the seam that lets one `.values` row back several tiles
/// (cost-only, tokens-only, both) while the data is produced exactly once.
enum ValueSelection: Hashable, Sendable {
    /// Every value, in order — the combined reading, e.g. "$4.08 · 1.2M tokens".
    case all
    /// Only the values of one kind: `.dollars` for a cost-only tile, `.count` for a tokens-only tile.
    case kind(MetricKind)
    /// One specifically labeled value of a kind. Useful when one row carries several counts of the
    /// same kind, such as total, included, and additional AI credits.
    case labeled(MetricKind, String)

    func apply(to values: [MetricValue]) -> [MetricValue] {
        switch self {
        case .all:
            return values
        case .kind(let kind):
            return values.filter { $0.kind == kind }
        case .labeled(let kind, let label):
            return values.filter { $0.kind == kind && $0.label == label }
        }
    }
}
