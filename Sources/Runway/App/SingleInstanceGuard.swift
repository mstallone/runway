import AppKit
import Darwin

/// Workspace-based single-instance fallback and focus handoff. Used when `SingleInstanceLock` is
/// unavailable (e.g. unbundled launches) and to activate the existing copy when a duplicate exits.
/// The pure PID decision is separated from `NSRunningApplication` lookup for unit testing.
@MainActor
enum SingleInstanceGuard {
    /// Pure decision: returns the lowest peer PID smaller than `myPID` to yield to, or `nil` if
    /// this process should survive. Deterministic lowest-PID tie-breaking ensures concurrent
    /// launches always leave one survivor rather than both yielding.
    static func instanceToYieldTo(myPID: pid_t, runningPIDs: [pid_t]) -> pid_t? {
        guard let lowestPeer = runningPIDs.filter({ $0 != myPID }).min(), lowestPeer < myPID else {
            return nil
        }
        return lowestPeer
    }

    /// Live check + handoff. When another instance owns the slot, hands focus to the surviving copy
    /// and returns `true` so the caller bows out before grabbing the local-API port or adding a status
    /// item. Returns `false` (no-op) when we are the survivor, or when unbundled (`swift run`/preview)
    /// has no bundle identifier to match against.
    static func deferToExistingInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current
        // Filter out already-exited peers so yielding to a stale entry cannot leave zero survivors.
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter(isAlive)
        guard let survivorPID = instanceToYieldTo(
            myPID: me.processIdentifier,
            runningPIDs: running.map(\.processIdentifier)
        ) else {
            return false
        }
        // Resolved from the same snapshot the decision used, so the survivor is still present.
        running.first { $0.processIdentifier == survivorPID }?.activate()
        return true
    }

    /// Focus handoff without the lowest-PID decision: activates any other running copy with our
    /// bundle identifier. Used when `SingleInstanceLock` already told us a peer owns the slot —
    /// lock acquisition order is not PID order, so the peer may have a *higher* PID and
    /// `deferToExistingInstance()` would skip the activation. Best-effort: in the snapshot-miss
    /// race the peer may not be visible to LaunchServices yet, and that's fine — the lock, not
    /// this handoff, is what decides who survives.
    static func activateExistingInstance() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let myPID = NSRunningApplication.current.processIdentifier
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != myPID && isAlive($0) }?
            .activate()
    }

    /// LaunchServices can briefly retain a just-terminated copy in its snapshot under load;
    /// `isTerminated` checks AppKit state and `kill(pid, 0)` verifies process liveness with the kernel.
    private static func isAlive(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && kill(app.processIdentifier, 0) == 0
    }
}
