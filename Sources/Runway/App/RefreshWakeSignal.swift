import Foundation
import os

/// Sleeps the refresh loop between passes while waking early on provider-enablement changes and
/// suspending with zero timers while the user is away (displays asleep, screen locked, system
/// asleep, or session inactive).
///
/// Subscribes synchronously in `init` and buffers pending wakes so notifications posted mid-pass
/// or while away are coalesced and retained for the next active `waitForWake` call.
@MainActor
final class RefreshWakeSignal {
    private let center: NotificationCenter
    private let now: () -> Date
    /// `nonisolated(unsafe)` so the nonisolated `deinit` can unregister the observer; it is immutable
    /// after `init`, and `NotificationCenter` is documented thread-safe.
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    private var hasPendingWake = false
    private var activeWaiter: (id: UUID, finish: @MainActor (SegmentOutcome) -> Void)?

    init(
        name: Notification.Name = ProviderEnablementStore.didChangeNotification,
        center: NotificationCenter = .default,
        now: @escaping () -> Date = Date.init
    ) {
        self.center = center
        self.now = now
        self.observer = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.signalWake()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.signalWake()
                }
            }
        }
    }

    deinit {
        if let observer {
            center.removeObserver(observer)
        }
    }

    /// Suspends until a wake notification (including one buffered mid-pass), `timeout`, or task
    /// cancellation. When `presence` is supplied, pauses with zero timers while the user is away
    /// and resumes cleanly on return (returning immediately if `timeout` elapsed while away, or
    /// sleeping the remaining duration otherwise).
    func waitForWake(
        timeout: TimeInterval,
        presence: UserPresenceMonitor? = nil,
        systemWakeSettle: Duration = .seconds(1.5)
    ) async {
        let clamped = max(0, timeout)
        let deadline = now().addingTimeInterval(clamped)
        await waitForWake(
            until: deadline,
            maxRemaining: clamped,
            presence: presence,
            systemWakeSettle: systemWakeSettle
        )
    }

    func waitForWake(
        until deadline: Date,
        maxRemaining: TimeInterval? = nil,
        presence: UserPresenceMonitor? = nil,
        systemWakeSettle: Duration = .seconds(1.5)
    ) async {
        while !Task.isCancelled {
            if let presence, presence.isAway {
                await presence.waitUntilActive()
                guard !Task.isCancelled else { return }
                await presence.settleAfterSystemWakeIfNeeded(systemWakeSettle)
                guard !Task.isCancelled else { return }
                if presence.isAway { continue }
            }

            if hasPendingWake {
                hasPendingWake = false
                return
            }

            let rawRemaining = deadline.timeIntervalSince(now())
            guard rawRemaining > 0 else { return }
            let remaining = maxRemaining.map { min(rawRemaining, $0) } ?? rawRemaining

            let outcome = await waitActiveSegment(seconds: remaining, presence: presence)
            switch outcome {
            case .woke, .timedOut, .cancelled:
                return
            case .wentAway:
                continue
            }
        }
    }

    private enum SegmentOutcome {
        case woke
        case timedOut
        case wentAway
        case cancelled
    }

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

    private func waitActiveSegment(
        seconds: TimeInterval,
        presence: UserPresenceMonitor?
    ) async -> SegmentOutcome {
        guard !Task.isCancelled else { return .cancelled }
        if presence?.isAway == true { return .wentAway }
        if hasPendingWake {
            hasPendingWake = false
            return .woke
        }

        let waiterID = UUID()
        let cancelBox = TimerCancelBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SegmentOutcome, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                if presence?.isAway == true {
                    continuation.resume(returning: .wentAway)
                    return
                }
                if hasPendingWake {
                    hasPendingWake = false
                    continuation.resume(returning: .woke)
                    return
                }

                var resumed = false
                var awayObserverID: UUID?
                let finish: @MainActor (SegmentOutcome) -> Void = { [weak self, weak presence] outcome in
                    guard !resumed else { return }
                    resumed = true
                    cancelBox.cancel()
                    if let awayObserverID {
                        presence?.removeAwayObserver(id: awayObserverID)
                    }
                    if self?.activeWaiter?.id == waiterID {
                        self?.activeWaiter = nil
                    }
                    continuation.resume(returning: outcome)
                }

                activeWaiter = (id: waiterID, finish: finish)
                awayObserverID = presence?.addAwayObserver { finish(.wentAway) }

                let timer = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(seconds))
                    finish(Task.isCancelled ? .cancelled : .timedOut)
                }
                cancelBox.set(timer)
            }
        } onCancel: {
            cancelBox.cancel()
            Task { @MainActor [weak self] in
                self?.cancelActiveWaiter(id: waiterID)
            }
        }
    }

    private func signalWake() {
        if let waiter = activeWaiter {
            activeWaiter = nil
            waiter.finish(.woke)
        } else {
            hasPendingWake = true
        }
    }

    private func cancelActiveWaiter(id: UUID) {
        guard let waiter = activeWaiter, waiter.id == id else { return }
        activeWaiter = nil
        waiter.finish(.cancelled)
    }
}
