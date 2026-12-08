import Foundation

extension WidgetData {
    /// The reset beside the exhausted message, following the user's Reset Times setting
    /// ("Resets in 2d 6h" in countdown mode, "Resets Thu 6:00 PM" in exact-time mode) so every
    /// exhausted row fits uniformly without dropping the date on wider weekdays or 2-digit hours.
    func exhaustedWeeklyResetNote(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard let resetsAt else { return "Reset Time Unavailable" }
        guard let when = Formatters.compactWhenLabel(at: resetsAt, mode: resetDisplayMode, now: now, calendar: calendar),
              when != Formatters.imminent
        else { return "Resets \(Formatters.imminent)" }
        return resetDisplayMode == .relative ? "Resets in \(when)" : "Resets \(when)"
    }

    /// Hover inspect card for an exhausted-week row: names the metric and `Exhausted` status, and
    /// gives the reset in the complementary time format (matching spent limit tiles). Returns `nil`
    /// when the reset time is unavailable or already past-due ("Resets soon" on the row already says
    /// everything).
    func exhaustedWeeklyDetail(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> TileDetail? {
        guard exhaustedWeeklyTitle != nil, let resetsAt, resetsAt.timeIntervalSince(now) > 0 else { return nil }
        let other: ResetDisplayMode = resetDisplayMode == .relative ? .absolute : .relative
        guard let resets = Self.detailWhenLabel(at: resetsAt, mode: other, now: now, calendar: calendar),
              resets != Formatters.imminent else {
            return nil
        }
        return TileDetail(
            title: title,
            status: .init(label: "Exhausted", severity: .critical),
            rows: [.init(label: "Resets", value: resets)]
        )
    }
}
