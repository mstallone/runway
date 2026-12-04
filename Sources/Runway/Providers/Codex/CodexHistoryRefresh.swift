import Foundation

/// Runs at most one local history scan at a time and bounds how long a live quota refresh waits for
/// it. If a large rollout archive takes longer than `wait`, the caller gets `nil` and publishes live
/// quota immediately while the single scan finishes in the background; a later refresh collects the
/// completed result. Passing `wait: nil` waits in full (used by the one-shot CLI so exiting doesn't
/// abort an in-flight scan).
@MainActor
final class CodexHistoryRefresh<Value: Sendable> {
    private var task: Task<Void, Never>?
    private var completed: Value?

    deinit {
        task?.cancel()
    }

    func value(wait: Duration?, operation: @escaping @MainActor () async -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        if completed == nil && task == nil {
            task = Task(priority: .utility) { [weak self] in
                let value = await operation()
                guard !Task.isCancelled else { return }
                self?.completed = value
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
        guard !Task.isCancelled, let result = completed else { return nil }
        completed = nil
        task = nil
        return result
    }
}
