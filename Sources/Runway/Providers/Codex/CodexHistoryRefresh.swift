import Foundation

/// Runs at most one local history scan at a time and bounds how long a live quota refresh waits for
/// it. If a large rollout archive takes longer than `wait`, the caller gets `nil` (or a retained
/// result from an earlier deferred scan) and publishes live quota immediately while the single scan
/// finishes in the background. When a retained result is present, the next refresh also kicks off a
/// fresh scan within its wait budget so consistently slow archives never alternate pending/stale.
/// Passing `wait: nil` waits in full (used by the one-shot CLI so exiting doesn't abort a scan).
@MainActor
final class CodexHistoryRefresh<Value: Sendable> {
    private var task: Task<Void, Never>?
    private var completed: Value?

    var hasRetainedResult: Bool {
        completed != nil && task == nil
    }

    deinit {
        task?.cancel()
    }

    func value(wait: Duration?, operation: @escaping @MainActor () async -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let retained = completed
        completed = nil
        if task == nil {
            task = Task(priority: .utility) { [weak self] in
                let value = await operation()
                guard let self else { return }
                self.task = nil
                guard !Task.isCancelled else { return }
                self.completed = value
            }
        }
        if let wait {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: wait)
            while completed == nil && clock.now < deadline && !Task.isCancelled {
                // Active only while a refresh waits within its bounded budget, never an idle timer.
                try? await Task.sleep(for: min(.milliseconds(25), clock.now.duration(to: deadline)))
            }
        } else if let inFlight = task {
            await inFlight.value
        }
        guard !Task.isCancelled else {
            if completed == nil { completed = retained }
            return nil
        }
        if let fresh = completed {
            completed = nil
            return fresh
        }
        return retained
    }
}
