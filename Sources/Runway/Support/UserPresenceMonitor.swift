import AppKit
import Foundation
import os

/// Tracks whether the user is actively at the computer by observing display sleep/wake, system
/// sleep/wake, screen lock/unlock, and fast-user-switch session state.
///
/// Tracks independent `PauseReason` entries rather than a single boolean so waking a locked screen
/// (e.g., bumping the mouse on the Lock Screen) clears `.screensAsleep` while staying paused under
/// `.screenLocked` until the user actually unlocks.
@MainActor
final class UserPresenceMonitor {
    enum PauseReason: String, Hashable, Sendable, CaseIterable {
        case screensAsleep
        case systemAsleep
        case screenLocked
        case sessionInactive
    }

    static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
    static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    private(set) var pauseReasons: Set<PauseReason> = []
    /// Wall-clock timestamp of the most recent system wake (`.systemAsleep` cleared), shared so
    /// multiple polling loops can honor a short network settle without interfering with each other.
    private(set) var lastSystemWakeAt: Date?

    var isAway: Bool { !pauseReasons.isEmpty }
    var isActive: Bool { pauseReasons.isEmpty }

    private let now: () -> Date
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []

    private var activeWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var awayCallbacks: [UUID: @MainActor () -> Void] = [:]

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        now: @escaping () -> Date = Date.init
    ) {
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.now = now
        installObservers()
    }

    deinit {
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        for observer in distributedObservers {
            distributedCenter.removeObserver(observer)
        }
    }

    /// Explicit interactive UI open (e.g., clicking the menu bar over Screen Sharing while a
    /// physical monitor reports asleep) clears any stale pause state so polling resumes immediately.
    func noteUserInteraction() {
        guard !pauseReasons.isEmpty else { return }
        pauseReasons.removeAll()
        AppLog.info(.lifecycle, "User interaction observed; resuming background polling")
        resumeActiveWaiters()
    }

    /// Suspends until the user is active (or the current task is cancelled).
    func waitUntilActive() async {
        guard isAway, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard isAway, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                activeWaiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelActiveWaiter(id: id)
            }
        }
    }

    /// Registers a one-shot callback invoked the next time the user transitions to away.
    /// Returns a token for `removeAwayObserver(id:)`.
    func addAwayObserver(_ callback: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        awayCallbacks[id] = callback
        return id
    }

    func removeAwayObserver(id: UUID) {
        awayCallbacks.removeValue(forKey: id)
    }

    /// Sleeps until `deadline` while the user is active. If the user goes away before `deadline`,
    /// cancels the sleep timer (zero timers armed while away) and suspends until the user returns;
    /// upon return, returns immediately if `deadline` already passed or sleeps the remaining time
    /// (capped at `maxRemaining` so backward wall-clock jumps cannot stretch a wait).
    func sleepWhileActive(
        until deadline: Date,
        maxRemaining: TimeInterval? = nil,
        tolerance: Duration? = nil,
        systemWakeSettle: Duration = .zero
    ) async {
        while !Task.isCancelled {
            if isAway {
                await waitUntilActive()
                guard !Task.isCancelled else { return }
                await settleAfterSystemWakeIfNeeded(systemWakeSettle)
                guard !Task.isCancelled else { return }
                if isAway { continue }
            }

            let rawRemaining = deadline.timeIntervalSince(now())
            guard rawRemaining > 0 else { return }
            let remaining = maxRemaining.map { min(rawRemaining, $0) } ?? rawRemaining

            let completedWhileActive = await sleepInterruptibleByAway(
                seconds: remaining,
                tolerance: tolerance
            )
            if completedWhileActive || Task.isCancelled {
                return
            }
        }
    }

    /// Convenience wrapper that sleeps for `interval` seconds while active, pausing whenever the
    /// user goes away and resuming on return.
    func sleepWhileActive(
        for interval: TimeInterval,
        tolerance: Duration? = nil,
        systemWakeSettle: Duration = .zero
    ) async {
        let clamped = max(0, interval)
        await sleepWhileActive(
            until: now().addingTimeInterval(clamped),
            maxRemaining: clamped,
            tolerance: tolerance,
            systemWakeSettle: systemWakeSettle
        )
    }

    func sleepWhileActive(
        for duration: Duration,
        tolerance: Duration? = nil,
        systemWakeSettle: Duration = .zero
    ) async {
        await sleepWhileActive(
            for: Self.seconds(from: duration),
            tolerance: tolerance,
            systemWakeSettle: systemWakeSettle
        )
    }

    /// Waits any remaining system-wake settle period (interruptible if the user goes away again).
    func settleAfterSystemWakeIfNeeded(_ duration: Duration) async {
        let settleSeconds = Self.seconds(from: duration)
        guard settleSeconds > 0, let wakeAt = lastSystemWakeAt else { return }
        let remaining = wakeAt.addingTimeInterval(settleSeconds).timeIntervalSince(now())
        guard remaining > 0 else { return }
        _ = await sleepInterruptibleByAway(seconds: remaining, tolerance: nil)
    }

    // MARK: - State transitions

    func addPauseReason(_ reason: PauseReason) {
        let wasAway = isAway
        let inserted = pauseReasons.insert(reason).inserted
        guard inserted else { return }
        if !wasAway {
            AppLog.info(.lifecycle, "User away (\(reason.rawValue)); pausing background polling")
            fireAwayCallbacks()
        }
    }

    func removePauseReasons(_ reasons: Set<PauseReason>, fromSystemWake: Bool = false) {
        let wasAway = isAway
        let removedSystemSleep = reasons.contains(.systemAsleep) && pauseReasons.contains(.systemAsleep)
        var removedAny = false
        for reason in reasons where pauseReasons.remove(reason) != nil {
            removedAny = true
        }
        guard removedAny else { return }
        if fromSystemWake || removedSystemSleep {
            lastSystemWakeAt = now()
        }
        if wasAway, isActive {
            AppLog.info(.lifecycle, "User returned; resuming background polling")
            resumeActiveWaiters()
        }
    }

    // MARK: - Observers

    private func installObservers() {
        func observe(
            _ center: NotificationCenter,
            name: Notification.Name,
            action: @escaping @MainActor (UserPresenceMonitor) -> Void
        ) -> NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        action(self)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        action(self)
                    }
                }
            }
        }

        workspaceObservers = [
            observe(workspaceCenter, name: NSWorkspace.screensDidSleepNotification) {
                $0.addPauseReason(.screensAsleep)
            },
            observe(workspaceCenter, name: NSWorkspace.screensDidWakeNotification) {
                $0.removePauseReasons([.screensAsleep])
            },
            observe(workspaceCenter, name: NSWorkspace.willSleepNotification) {
                $0.addPauseReason(.systemAsleep)
            },
            observe(workspaceCenter, name: NSWorkspace.didWakeNotification) {
                $0.removePauseReasons([.systemAsleep], fromSystemWake: true)
            },
            observe(workspaceCenter, name: NSWorkspace.sessionDidResignActiveNotification) {
                $0.addPauseReason(.sessionInactive)
            },
            observe(workspaceCenter, name: NSWorkspace.sessionDidBecomeActiveNotification) {
                $0.removePauseReasons([.sessionInactive])
            },
        ]

        distributedObservers = [
            observe(distributedCenter, name: Self.screenLockedNotification) {
                $0.addPauseReason(.screenLocked)
            },
            observe(distributedCenter, name: Self.screenUnlockedNotification) {
                // Unlocking confirms an active display even if a display-wake event was missed.
                $0.removePauseReasons([.screenLocked, .screensAsleep])
            },
        ]
    }

    // MARK: - Waiter plumbing

    private final class TimerCancelBox: Sendable {
        private let state = OSAllocatedUnfairLock<(task: Task<Void, Never>?, cancelled: Bool)>(
            initialState: (nil, false)
        )

        func set(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { box -> Bool in
                if box.cancelled { return true }
                box.task = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        func cancel() {
            let task = state.withLock { box -> Task<Void, Never>? in
                box.cancelled = true
                let current = box.task
                box.task = nil
                return current
            }
            task?.cancel()
        }
    }

    /// Sleeps for `seconds`, returning `true` if the timer completed while active or `false` if
    /// interrupted by the user going away (or task cancellation).
    private func sleepInterruptibleByAway(seconds: TimeInterval, tolerance: Duration?) async -> Bool {
        guard isActive, !Task.isCancelled else { return false }
        let callbackID = UUID()
        let cancelBox = TimerCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                guard isActive, !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                var resumed = false
                let finish: @MainActor (Bool) -> Void = { [weak self] didComplete in
                    guard !resumed else { return }
                    resumed = true
                    cancelBox.cancel()
                    self?.awayCallbacks.removeValue(forKey: callbackID)
                    continuation.resume(returning: didComplete)
                }
                awayCallbacks[callbackID] = { finish(false) }
                let timer = Task { @MainActor [weak self] in
                    if let tolerance {
                        try? await Task.sleep(for: .seconds(seconds), tolerance: tolerance)
                    } else {
                        try? await Task.sleep(for: .seconds(seconds))
                    }
                    guard let self else {
                        finish(false)
                        return
                    }
                    finish(!Task.isCancelled && self.isActive)
                }
                cancelBox.set(timer)
            }
        } onCancel: {
            cancelBox.cancel()
            Task { @MainActor [weak self] in
                self?.awayCallbacks.removeValue(forKey: callbackID)?()
            }
        }
    }

    private func resumeActiveWaiters() {
        let waiters = activeWaiters
        activeWaiters.removeAll(keepingCapacity: true)
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    private func fireAwayCallbacks() {
        let callbacks = awayCallbacks
        awayCallbacks.removeAll(keepingCapacity: true)
        for callback in callbacks.values {
            callback()
        }
    }

    private func cancelActiveWaiter(id: UUID) {
        activeWaiters.removeValue(forKey: id)?.resume()
    }

    private static func seconds(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) * 1e-18
    }
}
