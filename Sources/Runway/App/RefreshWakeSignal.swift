import Foundation

/// Sleeps the refresh loop between passes while waking early on provider-enablement changes.
///
/// Subscribes synchronously in `init` into a `.bufferingNewest(1)` `AsyncStream`, so notifications
/// posted mid-pass are coalesced and retained for the next `waitForWake` call instead of being lost.
@MainActor
final class RefreshWakeSignal {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let center: NotificationCenter
    /// `nonisolated(unsafe)` so the nonisolated `deinit` can unregister the observer; it is immutable
    /// after `init`, and `NotificationCenter` is documented thread-safe.
    private nonisolated(unsafe) let observer: NSObjectProtocol

    init(
        name: Notification.Name = ProviderEnablementStore.didChangeNotification,
        center: NotificationCenter = .default
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.stream = stream
        self.continuation = continuation
        self.center = center
        // Registered synchronously, so no notification posted after `init` returns can be missed.
        // The continuation is `Sendable`; yielding from whatever context posts is safe.
        self.observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in
            continuation.yield()
        }
    }

    deinit {
        center.removeObserver(observer)
        continuation.finish()
    }

    /// Suspends until a wake notification (including one buffered mid-pass), `timeout`, or task
    /// cancellation. Assumes a single sequential consumer; if a timeout and wake race, the leftover
    /// buffered wake only triggers a harmless cache-hit pass.
    func waitForWake(timeout: TimeInterval) async {
        let timer = Task { [continuation] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            continuation.yield()
        }
        defer { timer.cancel() }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}
