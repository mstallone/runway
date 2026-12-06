import Foundation

// MARK: - Pace (meter state)

extension WidgetData {
    /// The inputs pacing needs, present only for a bounded metric with a known reset window. `nil`
    /// short-circuits the live pace verdict (the bar falls back to absolute level bands)
    /// (e.g. unbounded rows, no-data rows, rows whose reset/period cadence is unknown).
    private var paceContext: (limit: Double, resetsAt: Date, period: TimeInterval)? {
        guard hasData, let limit, limit > 0, let resetsAt,
              let periodDurationMs, periodDurationMs > 0 else { return nil }
        return (limit, resetsAt, TimeInterval(periodDurationMs) / 1000)
    }

    /// Visual state driving bar color, pace tick, and warning copy (keyed off share used so the
    /// Used/Left toggle never flips severity):
    /// 1. `.noData`, 2. `.spent` (remainder rounds to 0 at display precision),
    /// 3. live pace verdict (`.healthy`, `.closeToLimit` with >=1% cushion, `.runningOut`),
    /// 4. absolute level bands (yellow >=80% used, red >=90% used).
    func meterState(now: Date = Date()) -> MeterState {
        guard hasData, let limit, limit > 0 else { return hasData ? .level(.normal) : .noData }
        if roundedAtDisplayPrecision(limit - used) <= 0 { return .spent }
        // A "Not started" session has nothing to pace yet — present a calm bar with no projection
        // copy or tick, so the bar and its hover never contradict the trailing "Not started" label.
        if isFreshSessionWindow(now: now) { return absoluteLevelState(used: used, limit: limit) }

        if let ctx = paceContext,
           let result = Pace.evaluate(used: used, limit: ctx.limit, resetsAt: ctx.resetsAt,
                                      periodDuration: ctx.period, now: now) {
            switch result.status {
            case .ahead:
                return .healthy(projectedFraction: result.projectedUsage / ctx.limit)
            case .onTrack:
                // A whole-percent 1% reading at the projection gate can land exactly on the limit.
                // Keep the same near-empty safeguard as `.behind` so it never becomes a red alarm.
                guard used / ctx.limit >= 0.05 else { return absoluteLevelState(used: used, limit: limit) }
                let projected = result.projectedUsage / ctx.limit
                let spare = Int(((1 - projected) * 100).rounded())
                guard spare >= 1 else { return .runningOut(eta: nil, projectedFraction: projected) }
                return .closeToLimit(spare: "~\(spare)% spare", projectedFraction: projected)
            case .behind:
                // Coarse whole-percent meters can read 1% used very early in a window; linear
                // extrapolation then projects a bogus blow-out while the headline still shows ~99%
                // left. When >95% of the quota clearly remains (used below
                // 5%), distrust the projection entirely and use the absolute level bands instead — a
                // calm bar with no projection copy, never a fabricated "~N% left at reset" cushion.
                guard used / ctx.limit >= 0.05 else { return absoluteLevelState(used: used, limit: limit) }
                let eta = Pace.secondsToRunOut(used: used, limit: ctx.limit, resetsAt: ctx.resetsAt,
                                               periodDuration: ctx.period, now: now)
                    .flatMap { Formatters.deadlineLabel("Limit", at: now.addingTimeInterval($0),
                                                        mode: resetDisplayMode, now: now) }
                return .runningOut(eta: eta, projectedFraction: result.projectedUsage / ctx.limit)
            }
        }

        return absoluteLevelState(used: used, limit: limit)
    }

    /// Fallback level band when no reliable pace projection is available (yellow >=80%, red >=90%).
    private func absoluteLevelState(used: Double, limit: Double) -> MeterState {
        let percentUsed = (min(max(used / limit, 0), 1) * 100).rounded()
        if percentUsed >= 90 { return .level(.critical) }
        if percentUsed >= 80 { return .level(.warning) }
        return .level(.normal)
    }

    /// When the limit runs out at the current burn rate, or `nil` when it is not on course to (or
    /// has no reset window to pace against). The date behind `MeterState.runningOut`'s `eta` copy.
    func runOutDate(now: Date = Date()) -> Date? {
        guard let ctx = paceContext,
              let seconds = Pace.secondsToRunOut(used: used, limit: ctx.limit, resetsAt: ctx.resetsAt,
                                                 periodDuration: ctx.period, now: now)
        else { return nil }
        return now.addingTimeInterval(seconds)
    }

    /// Even-pace tick position on the bar (0...1), or `nil` when hidden. Always the elapsed fraction
    /// of the reset window, framed like the fill (Used view → share used at an even burn; Left view →
    /// share remaining). Yellow and red pace states always show it; blue `healthy` only when
    /// `alwaysShowPacing` is on. Spent, no-data, and rows without a reset window never show a tick.
    func paceTick(for state: MeterState, now: Date = Date()) -> Double? {
        switch state {
        case .spent, .noData, .level: return nil
        case .healthy: guard alwaysShowPacing else { return nil }
        case .closeToLimit, .runningOut: break
        }
        guard let ctx = paceContext else { return nil }
        let windowStart = ctx.resetsAt.addingTimeInterval(-ctx.period)
        let elapsed = now.timeIntervalSince(windowStart)
        guard elapsed >= Pace.minimumElapsed(periodDuration: ctx.period), now < ctx.resetsAt else { return nil }
        let elapsedFraction = min(max(elapsed / ctx.period, 0), 1)
        return displayMode == .remaining ? 1 - elapsedFraction : elapsedFraction
    }

    /// Trailing text on the bounded primary row, reset-display-mode aware. Priority mirrors
    /// `boundedSubtitle`, but a concrete reset honors `resetDisplayMode` (relative ⟷ absolute).
    /// Session-window rows show "Not started" while the rolling window has not begun.
    func boundedTrailingText(now: Date = Date()) -> String? {
        guard hasData else { return Self.noDataSubtitle }
        if let subtitleOverride { return subtitleOverride }
        if isFreshSessionWindow(now: now) { return "Not started" }
        if let resetsAt {
            return resetDisplayMode == .absolute
                ? Formatters.resetAbsoluteLabel(at: resetsAt, now: now)
                : Formatters.resetRelativeLabel(until: resetsAt, now: now)
        }
        return boundedSubtitle // period cadence / dollar limit / count suffix — nothing to flip
    }

    /// How a session-window meter tells a not-yet-started window from an in-flight one.
    enum SessionStartSignal: Hashable {
        /// Zero usage with a reset still ahead is the fresh signal: the provider reports a reset instant
        /// even for an untouched window, so `used == 0` is what marks it as fresh.
        case zeroUsage
        /// Missing reset date indicates an untouched window (whole-percent providers like OpenCode
        /// and `agy` can read 0% while already in flight, so zero usage alone is not trusted).
        case missingResetDate
    }

    /// True when a session-window meter has not started yet according to `sessionStartSignal`.
    /// Reads frozen snapshot fields rather than `resetsAt - now` (which drifts between refreshes);
    /// `.zeroUsage` additionally requires `now < resetsAt` so expired snapshots fall back.
    func isFreshSessionWindow(now: Date = Date()) -> Bool {
        guard let sessionStartSignal, hasData, limit != nil, used <= 0 else { return false }
        switch sessionStartSignal {
        case .zeroUsage:
            guard let resetsAt else { return false }
            return now < resetsAt
        case .missingResetDate:
            return resetsAt == nil
        }
    }

    /// True when the limit carries a concrete reset date to display (false for limit/suffix
    /// context, fresh session windows, or missing reset dates).
    func hasResetLabel(now: Date = Date()) -> Bool {
        hasData && subtitleOverride == nil && resetsAt != nil && !isFreshSessionWindow(now: now)
    }

    /// Hover copy explaining the "Not started" trailing label: the rolling session window only begins
    /// once you send your first message, so there's no live countdown to show yet.
    static let freshSessionTooltip = "Sessions start after you send your first message."

    /// Hover copy for a "Not started" session, the one thing its time line cannot say for itself.
    /// `nil` for every other limit: a reset already prints its time.
    func notStartedTooltip(now: Date = Date()) -> String? {
        isFreshSessionWindow(now: now) ? Self.freshSessionTooltip : nil
    }
}
