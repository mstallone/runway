import Foundation

/// Runs at most one local history scan at a time and bounds how long a live quota refresh waits for
/// it. If a large rollout archive takes longer than `wait`, the caller gets `latest` (`nil` until
/// the first scan finishes, then the most recent completed scan) and publishes live quota
/// immediately while the single scan finishes in the background. Passing `wait: nil` waits in full
/// (used by the one-shot CLI so exiting doesn't abort a scan).
@MainActor
final class CodexHistoryRefresh<Value: Sendable> {
    private var task: Task<Void, Never>?
    private var latest: Value?
    private var generation: UInt64 = 0

    var hasCompletedResult: Bool {
        latest != nil && task == nil
    }

    deinit {
        task?.cancel()
    }

    func value(wait: Duration?, operation: @escaping @MainActor () async -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let startGeneration = generation
        if task == nil {
            task = Task { [weak self] in
                let value = await operation()
                guard let self else { return }
                self.task = nil
                guard !Task.isCancelled else { return }
                self.latest = value
                self.generation &+= 1
            }
        }
        if let wait {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: wait)
            while generation == startGeneration && clock.now < deadline && !Task.isCancelled {
                // Active only while a refresh waits within its bounded budget, never an idle timer.
                try? await Task.sleep(for: min(.milliseconds(25), clock.now.duration(to: deadline)))
            }
        } else if let inFlight = task {
            await inFlight.value
        }
        guard !Task.isCancelled else { return nil }
        if generation == startGeneration, latest != nil, task != nil {
            AppLog.info(LogTag.plugin("codex"), "local history scan still running; serving previous completed history")
        }
        return latest
    }
}
