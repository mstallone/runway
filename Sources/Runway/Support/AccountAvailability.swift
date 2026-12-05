import Foundation

/// Whether an account can be used right now, read from its card's rows — the same per-limit
/// verdict that colors the tiles, so the two can never disagree.
enum AccountAvailability {
    /// The account's shared weekly limit is spent (whether shown Always Visible as an exhausted
    /// message or tucked On Demand as a spent limit). The card's mark and name fade, the way the
    /// account's icon does in the menu bar. A spent independent pool (Spark, Gemini) leaves the
    /// account usable, matching `WeeklyQuotaVisibility.menuBarIsExhausted`.
    static func isExhausted(_ rows: [ResolvedRow], now: Date = Date()) -> Bool {
        rows.contains { row in
            guard WeeklyQuotaVisibility.blocksAccount(row.descriptor) else { return false }
            return row.data.exhaustedWeeklyTitle != nil
                || (row.data.isLimitTile && row.data.meterState(now: now) == .spent)
        }
    }

    /// Nothing says the account is out: its usage loaded, its shared week is not spent, and no
    /// account-wide limit (Always Visible or On Demand) is spent. Independent pools (Spark,
    /// Gemini) do not mark the whole account unready. Counted for a grouped provider's
    /// "2 of 5 ready".
    static func isUsable(_ card: ResolvedCard, now: Date = Date()) -> Bool {
        let rows = card.alwaysRows + card.expandedRows
        return card.message == nil
            && !isExhausted(rows, now: now)
            && !rows.contains {
                !WeeklyQuotaVisibility.isIndependentPool($0.descriptor)
                    && $0.data.isLimitTile
                    && $0.data.meterState(now: now) == .spent
            }
    }
}
