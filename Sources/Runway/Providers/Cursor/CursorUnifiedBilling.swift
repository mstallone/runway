import Foundation

/// Billing responses for a unified account whose Cursor, X, and Grok plans are merged.
struct CursorUnifiedBilling {
    var creditBalance: [String: Any]?
    var usageStatus: [String: Any]?
}

extension CursorUsageMapper {
    /// Prepaid credit balance for a unified Cursor/X/Grok account. Hidden when absent or zero,
    /// matching non-unified `appendCredits` (Connect JSON omits zero-valued fields).
    static func appendUnifiedCredits(_ balance: [String: Any]?, to lines: inout [MetricLine]) {
        guard let balance,
              let remainingCents = ProviderParse.number(balance["usdRemainingCents"]),
              remainingCents > 0
        else { return }
        lines.append(.values(
            label: "Credits",
            values: [MetricValue(number: ProviderParse.centsToDollars(remainingCents), kind: .dollars)]
        ))
    }

    /// Monthly additional usage past the weekly included pool on a unified account.
    static func appendAdditionalUsage(_ status: [String: Any]?, to lines: inout [MetricLine]) {
        guard let status,
              (status["availability"] as? String ?? "available") == "available",
              let monthly = status["monthlyUsage"] as? [String: Any],
              monthly["additionalUsageOff"] as? Bool != true
        else { return }
        let limitCents = ProviderParse.number(monthly["limitCents"])
        guard limitCents != 0 else { return }
        let used = ProviderParse.centsToDollars(max(0, ProviderParse.number(monthly["usedCents"]) ?? 0))
        guard let limitCents, limitCents > 0 else {
            if used > 0 {
                lines.append(.values(label: "On-demand", values: [MetricValue(number: used, kind: .dollars)]))
            }
            return
        }
        let resetsAt = (monthly["resetsAt"] as? String).flatMap(RunwayISO8601.date(from:))
        let start = (monthly["periodStart"] as? String).flatMap(RunwayISO8601.date(from:))
        let periodMs: Int
        if let start, let resetsAt, resetsAt > start,
           let durationMs = ProviderParse.nonnegativeInt((resetsAt.timeIntervalSince(start) * 1000).rounded(.towardZero)) {
            periodMs = durationMs
        } else {
            periodMs = MetricPeriod.monthMs
        }
        lines.append(.progress(
            label: "On-demand",
            used: used,
            limit: ProviderParse.centsToDollars(limitCents),
            format: .dollars,
            resetsAt: resetsAt,
            periodDurationMs: periodMs
        ))
    }
}
