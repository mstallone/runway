import Foundation
import Observation

/// Shared popover wall clock: ticks `perSecond` (footer countdown) and `halfMinute` (relative reset
/// labels) while the popover is open, and stops when it closes. `start()` stamps `perSecond` when
/// at least 1s has elapsed and `halfMinute` only when at least 30s (or a backward clock jump) has
/// elapsed, so reopening within 30s avoids invalidating every dated tile and row on screen.
@MainActor
@Observable
final class DashboardClock {
    private(set) var perSecond: Date
    private(set) var halfMinute: Date
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var hasStarted = false

    init(now: @escaping () -> Date = Date.init) {
        let initial = now()
        self.now = now
        self.perSecond = initial
        self.halfMinute = initial
    }

    /// Idempotent; called from the panel-show chokepoint.
    func start() {
        guard ticker == nil else { return }
        let current = now()
        if !hasStarted {
            hasStarted = true
            perSecond = current
            halfMinute = current
        } else {
            let secondElapsed = current.timeIntervalSince(perSecond)
            if secondElapsed >= 1 || secondElapsed < 0 {
                perSecond = current
            }
            let halfMinuteElapsed = current.timeIntervalSince(halfMinute)
            if halfMinuteElapsed >= 30 || halfMinuteElapsed < 0 {
                halfMinute = current
            }
        }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                let current = self.now()
                self.perSecond = current
                // Measure wall time rather than ticks so wake-from-sleep refreshes immediately and
                // backward system clock adjustments rebase instead of freezing dated rows.
                let elapsed = current.timeIntervalSince(self.halfMinute)
                if elapsed >= 30 || elapsed < 0 {
                    self.halfMinute = current
                }
            }
        }
    }

    /// Called from every panel-hide chokepoint. The dates keep their last values (nothing on screen
    /// reads them while hidden), so stopping never invalidates the hidden tree.
    func stop() {
        ticker?.cancel()
        ticker = nil
    }
}
