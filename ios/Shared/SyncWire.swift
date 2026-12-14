import Foundation

/// Decode-only mirrors of the payloads Runway for Mac publishes to CloudKit (one `DeviceUsage`
/// record per device, `history` + `snapshot` byte fields). The wire contract is the schema string
/// inside each payload — `runway.history.v2` and `runway.snapshot.v1` — written and round-trip
/// tested by the Mac app. Decoding ignores keys it doesn't render, so additive Mac-side changes
/// never break this app; a schema bump surfaces as a friendly "update" message instead.
enum SyncWire {
    static let historySchemas: Set<String> = ["runway.history.v1", "runway.history.v2"]
    static let snapshotSchemas: Set<String> = ["runway.snapshot.v1"]

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - History payload (merged for cross-device totals)

struct HistoryDocument: Decodable {
    var schema: String
    var deviceID: String
    var deviceName: String
    var updatedAt: Date
    var providers: [String: ProviderHistory]
    var identities: [String: String]?
}

struct ProviderHistory: Decodable {
    var series: DailySeries
    /// Day → names of models the Mac couldn't price; their usage is EXCLUDED from `series`, so
    /// combined totals must warn when any fall inside the displayed window.
    var unknownModelsByDay: [String: [String]]?
}

struct DailySeries: Decodable {
    var daily: [DailyEntry]
}

struct DailyEntry: Decodable {
    var date: String
    var totalTokens: Int
    var costUSD: Double?
}

// MARK: - Snapshot payload (each device's live rendered state)

struct SnapshotDocument: Decodable {
    var schema: String
    var deviceID: String
    var deviceName: String
    var updatedAt: Date
    var snapshots: [String: ProviderSnapshotWire]
    var providerErrors: [String: String]
    /// Display names for error-only providers (no snapshot to take a title from).
    var providerNames: [String: String]?
    /// The `providerErrors` entries that are the Mac's neutral connect prompt (a credential exists
    /// there but hasn't been loaded into its app session) rather than a real failure — rendered
    /// with a muted key glyph instead of the warning triangle. Absent from older Macs' records.
    var providerConnectPrompts: Set<String>?

    /// Whether this provider's error entry is the neutral connect prompt.
    func errorIsConnectPrompt(_ providerID: String) -> Bool {
        providerConnectPrompts?.contains(providerID) == true
    }
}

struct ProviderSnapshotWire: Decodable {
    var providerID: String
    var displayName: String
    var plan: String?
    var refreshedAt: Date
    var warning: String?
    /// Whether `warning` is the Mac's neutral connect prompt rather than something needing a fix.
    var warningIsConnectPrompt: Bool?
    var lines: [MetricLineWire]
    var lineTitles: [String: String]?

    func displayTitle(for label: String) -> String {
        lineTitles?[label] ?? label
    }
}

extension ProviderSnapshotWire {
    /// Share of the weekly quota still available (0…100), shown at the right edge of the collapsed
    /// provider row. Providers label that meter differently ("Weekly", "Weekly quota", "Weekly
    /// Usage"), so the label is matched loosely first and a roughly-seven-day meter period is the
    /// fallback. Providers with two weekly windows (Codex's Spark, Antigravity's Claude pool) list
    /// the primary one first, so the first match wins; providers with no weekly meter (Cursor,
    /// Copilot) show nothing rather than borrowing another window's number.
    var weeklyRemainingPercent: String? {
        weeklyPercent { label, _ in label.localizedCaseInsensitiveContains("weekly") }
            ?? weeklyPercent { _, periodMs in periodMs.map { (6...8).contains($0 / 86_400_000) } ?? false }
    }

    private func weeklyPercent(where matches: (String, Int?) -> Bool) -> String? {
        for case .progress(let label, let used, let limit, _, _, let periodMs) in lines
        where limit > 0 && matches(label, periodMs) {
            return UsageFormat.percent(limit - used, limit: limit)
        }
        return nil
    }
}

struct MetricValueWire: Decodable {
    var number: Double
    var kind: MetricKindWire
    var label: String?
    var estimated: Bool
    var currencyCode: String?
}

enum MetricKindWire: String, Decodable {
    case percent, dollars, count
}

struct ProgressFormatWire: Decodable {
    var kind: MetricKindWire
    var suffix: String?
    var currencyCode: String?

    private enum CodingKeys: String, CodingKey {
        case kind, suffix, code
    }

    init(kind: MetricKindWire, suffix: String? = nil, currencyCode: String? = nil) {
        self.kind = kind
        self.suffix = suffix
        self.currencyCode = currencyCode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = try container.decode(String.self, forKey: .kind)
        switch rawKind {
        case "percent":
            kind = .percent
            suffix = nil
            currencyCode = nil
        case "dollars":
            kind = .dollars
            suffix = nil
            currencyCode = nil
        case "currency":
            kind = .dollars
            suffix = nil
            currencyCode = try container.decodeIfPresent(String.self, forKey: .code)
        case "count":
            kind = .count
            suffix = try container.decodeIfPresent(String.self, forKey: .suffix)
            currencyCode = nil
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unsupported progress format kind: \(rawKind)"
            )
        }
    }
}

/// The rendered rows a Mac's dashboard shows, in wire form. Unknown line types decode as
/// `.unsupported` rather than failing the whole snapshot, so a newer Mac can add row kinds freely.
enum MetricLineWire: Decodable {
    case text(label: String, value: String, subtitle: String?)
    case values(label: String, values: [MetricValueWire], unknownModels: [String], expiriesAt: [Date])
    case progress(label: String, used: Double, limit: Double, format: ProgressFormatWire, resetsAt: Date?, periodDurationMs: Int?)
    case badge(label: String, text: String, subtitle: String?)
    case chart(label: String, points: [ChartPointWire], note: String?)
    case unsupported

    var label: String? {
        switch self {
        case .text(let label, _, _), .values(let label, _, _, _), .progress(let label, _, _, _, _, _),
             .badge(let label, _, _), .chart(let label, _, _):
            return label
        case .unsupported:
            return nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, label, value, values, used, limit, format, resetsAt, periodDurationMs, unknownModels, expiriesAt, text, points, note, subtitle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let label = try container.decode(String.self, forKey: .label)
        switch try container.decode(String.self, forKey: .type) {
        case "text":
            self = .text(
                label: label,
                value: try container.decode(String.self, forKey: .value),
                subtitle: try container.decodeIfPresent(String.self, forKey: .subtitle)
            )
        case "values":
            self = .values(
                label: label,
                values: try container.decode([MetricValueWire].self, forKey: .values),
                unknownModels: try container.decodeIfPresent([String].self, forKey: .unknownModels) ?? [],
                expiriesAt: try container.decodeIfPresent([Date].self, forKey: .expiriesAt) ?? []
            )
        case "progress":
            guard let format = try? container.decode(ProgressFormatWire.self, forKey: .format) else {
                self = .unsupported
                return
            }
            self = .progress(
                label: label,
                used: try container.decode(Double.self, forKey: .used),
                limit: try container.decode(Double.self, forKey: .limit),
                format: format,
                resetsAt: try container.decodeIfPresent(Date.self, forKey: .resetsAt),
                periodDurationMs: try container.decodeIfPresent(Int.self, forKey: .periodDurationMs)
            )
        case "badge":
            self = .badge(
                label: label,
                text: try container.decode(String.self, forKey: .text),
                subtitle: try container.decodeIfPresent(String.self, forKey: .subtitle)
            )
        case "chart":
            self = .chart(
                label: label,
                points: try container.decode([ChartPointWire].self, forKey: .points),
                note: try container.decodeIfPresent(String.self, forKey: .note)
            )
        default:
            self = .unsupported
        }
    }
}

struct ChartPointWire: Decodable {
    var value: Double
    var label: String
    var valueLabel: String?
}

// MARK: - Display formatting

enum UsageFormat {
    static func dollars(_ value: Double) -> String {
        currency(value, code: nil)
    }

    static func currency(_ value: Double, code: String?) -> String {
        let resolvedCode = code?.uppercased() ?? "USD"
        let style = FloatingPointFormatStyle<Double>.Currency(code: resolvedCode, locale: Locale(identifier: "en_US"))
        if abs(value) >= 1_000 {
            return value.formatted(style.precision(.fractionLength(0)))
        }
        return value.formatted(style)
    }

    /// Counts below a million print in full with thousands separators ("58,342"); larger ones
    /// stay compact ("1.2M", "3.4B") so rows don't overflow.
    static func tokens(_ value: Double) -> String {
        let magnitude = abs(value)
        switch magnitude {
        case 1_000_000_000...: return String(format: "%.1fB", value / 1_000_000_000)
        case 1_000_000...: return String(format: "%.1fM", value / 1_000_000)
        // Integral counts print whole ('58,342'); fractional counts (a Kimi balance, Copilot
        // credits) keep their precision instead of rounding to a wrong whole number.
        default: return value.formatted(.number.precision(.fractionLength(0...2)))
        }
    }

    static func count(_ number: Double, label: String?) -> String {
        let text = tokens(number)
        guard let label, !label.isEmpty else { return text }
        if (label == "tokens" || label == "credits"), text == tokens(1) {
            return "\(text) \(label.dropLast())"
        }
        return "\(text) \(label)"
    }

    static func percent(_ amount: Double, limit: Double = 100) -> String {
        guard limit > 0 else { return "0%" }
        // Preserve exact half percentages like 14.5 when the wire already uses a 100-point scale.
        let value = limit == 100 ? amount : amount / limit * 100
        guard value.isFinite else { return "0%" }
        return "\(Int(min(max(value, 0), 100).rounded()))%"
    }

    static func value(_ value: MetricValueWire) -> String {
        switch value.kind {
        // "~" marks spend imputed locally by the Mac rather than measured or billed.
        case .dollars: return (value.estimated ? "~" : "") + currency(value.number, code: value.currencyCode)
        case .percent: return percent(value.number)
        case .count: return count(value.number, label: value.label)
        }
    }

    /// "5h" / "7d" cadence for period-only meters (no exact reset instant on the wire).
    static func period(ms: Int) -> String {
        let hours = Double(ms) / 3_600_000
        return hours < 48 ? "\(Int(hours.rounded()))h" : "\(Int((hours / 24).rounded()))d"
    }

    static func remaining(_ remaining: Double, limit: Double, format: ProgressFormatWire) -> String {
        switch format.kind {
        case .percent: return percent(remaining, limit: limit) + " left"
        case .dollars:
            return "\(currency(remaining, code: format.currencyCode)) of \(currency(limit, code: format.currencyCode)) left"
        case .count:
            let suffix = format.suffix.map { " \($0)" } ?? ""
            return "\(tokens(remaining)) of \(tokens(limit))\(suffix) left"
        }
    }
}
