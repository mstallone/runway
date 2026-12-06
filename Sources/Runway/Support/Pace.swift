import Foundation

/// Burn-rate pacing for bounded metrics: projects current usage to the end of the reset window to
/// drive severity color, spare markers, hover tooltips, and "Runs out in ..." estimates.
enum Pace {
    enum Status {
        case ahead     // projected to finish with ≥10% of the quota to spare → calm blue
        case onTrack   // projected to land inside the last 10% — cutting it close → amber
        case behind    // projected to blow past the limit before reset → red
    }

    /// Classification plus projected end-of-period usage in the same units as `used` and `limit`.
    struct Result {
        let status: Status
        let projectedUsage: Double
    }

    /// Minimum elapsed time into the reset window before burn-rate projection is meaningful.
    static func minimumElapsed(periodDuration: TimeInterval) -> TimeInterval {
        max(60, periodDuration * 0.01)
    }

    /// Evaluates pace, returning `nil` when the window is inactive, too early for a stable
    /// projection, or usage is still zero (no burn rate to project).
    static func evaluate(used: Double, limit: Double, resetsAt: Date, periodDuration: TimeInterval,
                         now: Date = Date()) -> Result? {
        guard limit > 0, periodDuration > 0, used > 0 else { return nil }
        let elapsed = now.timeIntervalSince(resetsAt.addingTimeInterval(-periodDuration))
        guard elapsed >= minimumElapsed(periodDuration: periodDuration), now < resetsAt else { return nil }

        let projected = used / elapsed * periodDuration
        if used >= limit { return Result(status: .behind, projectedUsage: projected) } // maxed → behind

        let status: Status
        if projected <= limit * 0.9 { status = .ahead }      // ≥10% projected to spare
        else if projected <= limit { status = .onTrack }     // lands inside the last 10%
        else { status = .behind }
        return Result(status: status, projectedUsage: projected)
    }

    /// Projected seconds until exhaustion when status is `.behind` and run-out precedes `resetsAt`.
    static func secondsToRunOut(used: Double, limit: Double, resetsAt: Date, periodDuration: TimeInterval,
                                now: Date = Date()) -> TimeInterval? {
        guard let result = evaluate(used: used, limit: limit, resetsAt: resetsAt,
                                    periodDuration: periodDuration, now: now),
              result.status == .behind else { return nil }
        let rate = result.projectedUsage / periodDuration   // usage per second at the current burn rate
        guard rate > 0 else { return nil }
        let eta = (limit - used) / rate                      // seconds until the remaining quota is gone
        let remaining = resetsAt.timeIntervalSince(now)
        guard eta > 0, eta < remaining else { return nil }
        return eta
    }
}
