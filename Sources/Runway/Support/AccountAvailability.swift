import Foundation

/// Whether an account can be used right now, read from its card's rows — the same per-limit
/// verdict that colors the tiles, so the two can never disagree.
enum AccountAvailability {
    /// The account's shared weekly limit is spent (whether shown Always Visible as an exhausted
    /// message or tucked On Demand as a spent limit). The card's mark and name fade, the way the
    /// account's icon does in the menu bar. A spent independent pool (Spark, Gemini) leaves the
    /// account usable, matching `WeeklyQuotaVisibility.menuBarIsExhausted`.
    static func isExhausted<S: Sequence>(_ rows: S, now: Date = Date()) -> Bool where S.Element == ResolvedRow {
        rows.contains { row in
            guard WeeklyQuotaVisibility.blocksAccount(row.descriptor) else { return false }
            return row.data.exhaustedWeeklyTitle != nil
                || (row.data.isLimitTile && row.data.meterState(now: now) == .spent)
        }
    }

    static func isExhausted(_ card: ResolvedCard, now: Date = Date()) -> Bool {
        isExhausted(card.alwaysRows, now: now) || isExhausted(card.expandedRows, now: now)
    }

    /// Nothing says the account is out: its usage loaded, its shared week is not spent, and no
    /// account-wide limit (Always Visible or On Demand) is spent. Independent pools (Spark,
    /// Gemini) do not mark the whole account unready. Counted for a grouped provider's
    /// "2 of 5 ready".
    static func isUsable(_ card: ResolvedCard, now: Date = Date()) -> Bool {
        guard card.message == nil, !isExhausted(card, now: now) else { return false }
        func blocksUsability(_ row: ResolvedRow) -> Bool {
            !WeeklyQuotaVisibility.isIndependentPool(row.descriptor)
                && row.data.isLimitTile
                && row.data.meterState(now: now) == .spent
        }
        return !card.alwaysRows.contains(where: blocksUsability)
            && !card.expandedRows.contains(where: blocksUsability)
    }
}
