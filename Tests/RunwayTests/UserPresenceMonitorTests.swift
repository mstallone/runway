import AppKit
import XCTest
@testable import Runway

@MainActor
final class UserPresenceMonitorTests: XCTestCase {
    func testWakingLockedDisplayStaysPausedUntilUnlock() {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)
        XCTAssertTrue(monitor.isActive)

        // Lock screen, then displays turn off.
        distributed.post(name: UserPresenceMonitor.screenLockedNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(monitor.pauseReasons, [.screenLocked, .screensAsleep])
        XCTAssertTrue(monitor.isAway)

        // Mouse bump wakes display on the Lock Screen — still locked, must stay away.
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(monitor.pauseReasons, [.screenLocked])
        XCTAssertTrue(monitor.isAway)

        // Unlocking clears lock and returns to active.
        distributed.post(name: UserPresenceMonitor.screenUnlockedNotification, object: nil)
        XCTAssertTrue(monitor.pauseReasons.isEmpty)
        XCTAssertTrue(monitor.isActive)
    }

    func testUnlockClearsMissedDisplayWakeAndSessionSwitchTracksIndependently() {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)

        distributed.post(name: UserPresenceMonitor.screenLockedNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)

        // Unlock without a prior screensDidWake clears both lock and screensAsleep, but session is still inactive.
        distributed.post(name: UserPresenceMonitor.screenUnlockedNotification, object: nil)
        XCTAssertEqual(monitor.pauseReasons, [.sessionInactive])
        XCTAssertTrue(monitor.isAway)

        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertTrue(monitor.isActive)
    }

    func testUserInteractionClearsStalePauseReasonsAndResumesWaiters() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)

        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertTrue(monitor.isAway)

        let resumed = expectation(description: "waiter resumed on user interaction")
        let waiter = Task { @MainActor in
            await monitor.waitUntilActive()
            resumed.fulfill()
        }
        await Task.yield()

        monitor.noteUserInteraction()
        await fulfillment(of: [resumed], timeout: 1)
        await waiter.value
        XCTAssertTrue(monitor.isActive)
    }

    func testSleepWhileActiveSuspendsWhileAwayAndReturnsImmediatelyWhenOverdue() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor = UserPresenceMonitor(
            workspaceCenter: workspace,
            distributedCenter: distributed,
            now: { currentTime }
        )

        let deadline = currentTime.addingTimeInterval(300)
        var finished = false
        let sleeper = Task { @MainActor in
            await monitor.sleepWhileActive(until: deadline)
            finished = true
        }
        await Task.yield()

        // Displays sleep 10s in, then stay off for 10 minutes (past the 5-minute deadline).
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        currentTime = currentTime.addingTimeInterval(600)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(finished, "sleepWhileActive must stay suspended while displays are asleep")

        // Displays wake: deadline already passed, so sleeper returns immediately.
        let wakeStart = Date()
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await sleeper.value
        XCTAssertTrue(finished)
        XCTAssertLessThan(Date().timeIntervalSince(wakeStart), 1)
    }

    func testSleepWhileActiveResumesRemainingDurationAfterBriefDisplaySleep() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)

        let start = Date()
        let deadline = start.addingTimeInterval(0.25)
        let sleeper = Task { @MainActor in
            await monitor.sleepWhileActive(until: deadline)
        }
        await Task.yield()

        // Sleep displays briefly for 60ms, then wake before the 250ms deadline.
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(60))
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)

        await sleeper.value
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.22)
    }

    func testRefreshWakeSignalBuffersEnablementWhileAwayAndWakesOnReturn() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let enablementCenter = NotificationCenter()
        let wakeName = Notification.Name("UserPresenceMonitorTests.enablement")

        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)
        let signal = RefreshWakeSignal(name: wakeName, center: enablementCenter)

        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)

        var woke = false
        let waitTask = Task { @MainActor in
            await signal.waitForWake(timeout: 300, presence: monitor, systemWakeSettle: .zero)
            woke = true
        }
        await Task.yield()

        // Enablement change while away must stay buffered and NOT wake while displays are off.
        enablementCenter.post(name: wakeName, object: nil)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(woke)

        // Once displays wake, the buffered enablement change wakes the loop immediately.
        let wakeStart = Date()
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await waitTask.value
        XCTAssertTrue(woke)
        XCTAssertLessThan(Date().timeIntervalSince(wakeStart), 1)
    }

    func testSystemWakeRecordsTimestampAndAppliesSettleDelay() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)

        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        let overdueDeadline = Date().addingTimeInterval(-60)
        let waitTask = Task { @MainActor in
            await monitor.sleepWhileActive(until: overdueDeadline, systemWakeSettle: .milliseconds(120))
        }
        await Task.yield()

        let wakeStart = Date()
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitTask.value
        XCTAssertNotNil(monitor.lastSystemWakeAt)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(wakeStart), 0.10)
    }

    func testCancellationUnblocksWaitUntilActiveAndSleepWhileActive() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let monitor = UserPresenceMonitor(workspaceCenter: workspace, distributedCenter: distributed)

        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)

        let waitTask = Task { @MainActor in
            await monitor.waitUntilActive()
        }
        let sleepTask = Task { @MainActor in
            await monitor.sleepWhileActive(for: 300)
        }
        await Task.yield()

        waitTask.cancel()
        sleepTask.cancel()

        let start = Date()
        await waitTask.value
        await sleepTask.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testBackwardWallClockJumpDoesNotStretchSleepPastOriginalInterval() async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor = UserPresenceMonitor(
            workspaceCenter: workspace,
            distributedCenter: distributed,
            now: { currentTime }
        )

        let sleeper = Task { @MainActor in
            await monitor.sleepWhileActive(for: 0.12)
        }
        await Task.yield()

        // Displays sleep and wall clock jumps backward by 1 hour while away.
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        currentTime = currentTime.addingTimeInterval(-3600)
        try? await Task.sleep(for: .milliseconds(20))

        // On wake, remaining sleep must be capped at the original 0.12s interval, not 3600.12s.
        let wakeStart = Date()
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await sleeper.value
        XCTAssertLessThan(Date().timeIntervalSince(wakeStart), 1.0)
    }
}
