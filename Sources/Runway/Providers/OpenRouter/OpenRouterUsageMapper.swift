import Foundation

struct OpenRouterSpend: Equatable, Sendable {
    var today: Double
    var week: Double
    var month: Double

    static let zero = OpenRouterSpend(today: 0, week: 0, month: 0)

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(today: lhs.today + rhs.today, week: lhs.week + rhs.week, month: lhs.month + rhs.month)
    }
}

/// Builds metric lines from the OpenRouter `/credits`, `/key`, and `/keys` payloads. Each endpoint
/// maps independently so the provider can show whatever succeeded: `/credits` carries Balance,
/// `/key` identifies management vs standard keys and carries tier + standard-key spend/cap, and
/// `/keys` sums period spend across listed keys in the default workspace for management keys.
enum OpenRouterUsageMapper {
    /// OpenRouter wraps every payload in `{ "data": { ... } }`.
    static func dataObject(_ body: Data) -> [String: Any]? {
        ProviderParse.jsonObject(body)?["data"] as? [String: Any]
    }

    /// Balance from `/credits`. Empty when the payload carries no usable total.
    static func creditsLines(from data: [String: Any]) -> [MetricLine] {
        guard let totalUsage = ProviderParse.number(data["total_usage"]) else { return [] }

        let used = max(0, totalUsage)
        // `total_credits` is the lifetime amount added to the account; balance is what's left of it.
        let totalCredits = max(0, ProviderParse.number(data["total_credits"]) ?? 0)

        // Balance: prepaid credits remaining. A real zero is shown ("$0.00 left"), never "No data".
        return [.values(
            label: "Balance",
            values: [MetricValue(number: max(0, totalCredits - used), kind: .dollars)]
        )]
    }

    /// Tier, management-key flag, and (for standard keys) period spend + optional per-key cap from
    /// `/key`. Management keys cannot run inference, so their own period spend is always zero; the
    /// provider aggregates `/api/v1/keys` for them instead. Missing `is_management_key` defaults to
    /// standard key behavior.
    static func keyMetrics(
        from data: [String: Any],
        now: Date = Date()
    ) -> (plan: String?, isManagementKey: Bool, lines: [MetricLine]) {
        let plan = (data["is_free_tier"] as? Bool).map { $0 ? "Free tier" : "Pay as you go" }
        let isManagementKey = (data["is_management_key"] as? Bool) == true
        if isManagementKey {
            return (plan, true, [])
        }

        var lines: [MetricLine] = []

        // Period spend straight from the API (not a local log scan), so a real zero is a measured zero.
        appendSpend(data["usage_daily"], label: "Today", into: &lines)
        appendSpend(data["usage_weekly"], label: "This Week", into: &lines)
        appendSpend(data["usage_monthly"], label: "This Month", into: &lines)

        // Per-key spend cap, when this key is configured with one. `usage` is lifetime spend on
        // the key; `limit_remaining` is what's left in the current window (daily/weekly/monthly
        // or lifetime), so used = limit - remaining.
        if let limit = ProviderParse.number(data["limit"]), limit > 0 {
            let remaining = max(0, ProviderParse.number(data["limit_remaining"]) ?? 0)
            let window = (data["limit_reset"] as? String)
                .flatMap { resetPeriods[$0] }
                .flatMap { utcCalendar.dateInterval(of: $0, for: now) }
            lines.append(.progress(
                label: "Key Limit",
                used: max(0, limit - remaining),
                limit: limit,
                format: .dollars,
                resetsAt: window?.end,
                periodDurationMs: window.map { Int($0.duration * 1000) }
            ))
        }

        return (plan, false, lines)
    }

    /// Parses one `/api/v1/keys` page into per-key period spend totals. Fails closed on missing
    /// spend fields so a schema change never silently produces a partial sum.
    static func keysPageSpend(from body: Data) throws -> [OpenRouterSpend] {
        guard let keys = ProviderParse.jsonObject(body)?["data"] as? [[String: Any]] else {
            throw OpenRouterUsageError.invalidResponse
        }
        return try keys.map { key in
            guard let today = ProviderParse.number(key["usage_daily"]),
                  let week = ProviderParse.number(key["usage_weekly"]),
                  let month = ProviderParse.number(key["usage_monthly"])
            else {
                throw OpenRouterUsageError.invalidResponse
            }
            return OpenRouterSpend(today: max(0, today), week: max(0, week), month: max(0, month))
        }
    }

    static func spendLines(_ spend: OpenRouterSpend) -> [MetricLine] {
        [
            ("Today", spend.today),
            ("This Week", spend.week),
            ("This Month", spend.month)
        ].map { label, amount in
            .values(label: label, values: [MetricValue(number: amount, kind: .dollars)])
        }
    }

    private static func appendSpend(_ value: Any?, label: String, into lines: inout [MetricLine]) {
        guard let amount = ProviderParse.number(value) else { return }
        lines.append(.values(label: label, values: [MetricValue(number: max(0, amount), kind: .dollars)]))
    }

    private static let resetPeriods: [String: Calendar.Component] = [
        "daily": .day,
        "weekly": .weekOfYear,
        "monthly": .month
    ]

    /// OpenRouter resets key limits at 00:00 UTC (daily), Monday 00:00 UTC (weekly), and the 1st at
    /// 00:00 UTC (monthly).
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .gmt
        return calendar
    }()
}
