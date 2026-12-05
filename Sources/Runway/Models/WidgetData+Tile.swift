import Foundation

/// What a card tile shows. A tile is always the same four lines — name, reading, bar, time — so
/// every account of a provider has one shape and only the values differ.
extension WidgetData {
    /// A limit: drawn as a tile with a bar. Not the exhausted-week message or a chart.
    var isLimitTile: Bool {
        isBounded && exhaustedWeeklyTitle == nil && !(isChart && hasData)
    }

    /// The limit's reading split for a tile: the number, and its Used/Left word small beside it.
    /// An overridden or missing value has no mode word and is shown whole.
    var limitReading: (value: String, word: String?) {
        guard hasData, valueTextOverride == nil else { return (headline, nil) }
        return (valueText, displayMode.label.lowercased())
    }

    /// Projected run-out timing shown beside the reading on a burning-fast tile, keeping the title
    /// clean and the reset line untouched while adding zero vertical height.
    struct TileRunOut: Equatable {
        /// Full inline label when width allows ("Out in 4h", "Out 5:40 PM", "Out soon").
        let full: String
        /// Compact fallback on narrower tiles ("4d 12h", "5:40 PM", "soon").
        let compact: String
        /// Full spoken phrase for VoiceOver ("Limit in 4h", "Limit today at 5:40 PM").
        let spoken: String
    }

    /// When a limit is projected to run out before it resets, returns its run-out label for the
    /// reading line; `nil` otherwise (including when projected to land right at reset).
    func tileRunOut(for state: MeterState, now: Date = Date(), calendar: Calendar = .current) -> TileRunOut? {
        guard case .runningOut(let eta?, _) = state,
              let date = runOutDate(now: now),
              let when = Formatters.compactWhenLabel(at: date, mode: resetDisplayMode, now: now, calendar: calendar)
        else { return nil }
        return TileRunOut(
            full: Self.labeled("Out", when: when, mode: resetDisplayMode),
            compact: when,
            spoken: eta
        )
    }

    /// Reset or status line printed under a tile's bar, with a compact form for tight columns so
    /// every tile keeps the same font size instead of scaling down unevenly.
    struct TileTime: Equatable {
        /// Full label when width allows ("Resets in 2h 15m", "Resets Sat 3:00 AM", "Not started").
        let full: String
        /// Shorter form for narrow tiles ("in 2h 15m", "Sat 3:00 AM"), omitting the "Resets"
        /// prefix; `nil` when there is no shorter variant (imminent resets or status text).
        let compact: String?
    }

    /// The one time a limit tile prints under its bar: always the labeled reset ("Resets in 2h 15m",
    /// "Resets 6:38 PM", "Resets Sat 3:00 AM", or "Resets soon"), or whatever else the limit has
    /// to say there ("Not started", "$20 limit", "No data").
    func tileTime(now: Date = Date(), calendar: Calendar = .current) -> String? {
        tileTimeLabel(now: now, calendar: calendar)?.full
    }

    /// Full and compact forms of the tile's reset/status line so `MetricTileView` can drop the
    /// "Resets" prefix via `ViewThatFits` on tight 3-column tiles at a fixed font size.
    func tileTimeLabel(now: Date = Date(), calendar: Calendar = .current) -> TileTime? {
        if hasResetLabel(now: now), let resetsAt,
           let when = Formatters.compactWhenLabel(at: resetsAt, mode: resetDisplayMode, now: now, calendar: calendar) {
            let full = Self.labeled("Resets", when: when, mode: resetDisplayMode)
            let compact = when == Formatters.imminent ? nil : Self.labeled(when: when, mode: resetDisplayMode)
            return TileTime(full: full, compact: compact)
        }
        return boundedTrailingText(now: now).map { TileTime(full: $0, compact: nil) }
    }

    /// Joins an optional verb prefix with a formatted time, inserting "in" for non-imminent
    /// countdowns ("Resets in 2h 15m", "Out soon", "in 2d 0h").
    private static func labeled(_ verb: String? = nil, when: String, mode: ResetDisplayMode) -> String {
        let body = (mode == .relative && when != Formatters.imminent) ? "in \(when)" : when
        return verb.map { "\($0) \(body)" } ?? body
    }
}

extension WidgetData {
    /// What hovering a tile adds: only what its four lines do not already say.
    struct TileDetail: Equatable {
        struct Row: Equatable {
            let label: String
            let value: String
        }

        var rows: [Row] = []
        /// A sentence that is not a label-and-value pair.
        var note: String?
    }

    /// - A limit on course to run out: when, in the complementary format (exact time when the tile
    ///   shows a countdown, and vice versa).
    /// - A limit being paced: where it lands at reset.
    /// - Any limit with a reset: the reset in the complementary format.
    /// - A session that has not started: why there is no countdown.
    /// `nil` when the tile already says everything (a level bar with no reset, no data).
    func tileDetail(for state: MeterState, now: Date = Date(), calendar: Calendar = .current) -> TileDetail? {
        guard isLimitTile else { return nil }
        let other: ResetDisplayMode = resetDisplayMode == .relative ? .absolute : .relative
        func when(_ date: Date) -> String? {
            Formatters.whenLabel(at: date, mode: other, now: now, calendar: calendar)
                .map { Self.labeled(when: $0, mode: other) }
        }
        var detail = TileDetail(note: notStartedTooltip(now: now))
        if case .runningOut(_?, _) = state, let runsOut = runOutDate(now: now).flatMap(when) {
            detail.rows.append(.init(label: "Runs Out", value: runsOut))
        }
        if let projection = state.projection {
            detail.rows.append(.init(label: "At Reset", value: projection))
        }
        if hasResetLabel(now: now), let resets = resetsAt.flatMap(when) {
            detail.rows.append(.init(label: "Resets", value: resets))
        }
        return detail.rows.isEmpty && detail.note == nil ? nil : detail
    }
}

extension Formatters {
    /// `whenLabel` cut down to fit a tile. `.relative` is unchanged ("2d 6h"). `.absolute` keeps
    /// only what the distance needs: the time today ("6:38 PM"), weekday and time within the week
    /// ("Sat 3:00 AM"), and the date beyond that ("Feb 15").
    static func compactWhenLabel(
        at date: Date,
        mode: ResetDisplayMode,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard mode == .absolute else { return whenLabel(at: date, mode: mode, now: now, calendar: calendar) }
        guard date.timeIntervalSince(now) > 0 else { return imminent }
        let dayDiff = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: date)
        ).day ?? 0
        let time = TimeFormatSetting.current.shortTime(date)
        if dayDiff <= 0 { return time }
        guard dayDiff < 7 else { return monthDayLabel(date) }
        var weekday = Date.FormatStyle.dateTime.weekday(.abbreviated)
        weekday.calendar = calendar
        weekday.timeZone = calendar.timeZone
        return "\(date.formatted(weekday)) \(time)"
    }
}
