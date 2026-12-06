import Foundation
import Observation

/// Shared popover wall clock: ticks `perSecond` (footer countdown) and `halfMinute` (relative reset
/// labels) while the popover is open, and stops when it closes. `start()` stamps both dates fresh so
/// reopening updates only rows whose displayed time changed without rebuilding row subtrees.
@MainActor
@Observable
final class DashboardClock {
    private(set) var perSecond = Date()
    private(set) var halfMinute = Date()
    @ObservationIgnored private var ticker: Task<Void, Never>?

    /// Idempotent; called from the panel-show chokepoint.
    func start() {
        guard ticker == nil else { return }
        let now = Date()
        perSecond = now
        halfMinute = now
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                let now = Date()
                self.perSecond = now
                // Measure wall time rather than ticks so wake-from-sleep refreshes immediately and
                // backward system clock adjustments rebase instead of freezing dated rows.
                let elapsed = now.timeIntervalSince(self.halfMinute)
                if elapsed >= 30 || elapsed < 0 {
                    self.halfMinute = now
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
