import Observation

/// Auto-clearing UI notice state with a replay counter (`trigger`) for transient pills.
/// Call `clear()` when the popover closes so a mid-countdown notice does not reappear on reopen.
@MainActor
@Observable
final class TransientNotice<Value> {
    private(set) var value: Value
    /// Bumped on every `present` so a `.id(trigger)`-keyed view replays its transition each time.
    private(set) var trigger = 0

    private let clearedValue: Value
    private let timeout: Duration
    @ObservationIgnored private var clearTask: Task<Void, Never>?

    /// - Parameters:
    ///   - clearedValue: the resting value shown when nothing is presented (e.g. `nil` / `false`).
    ///   - timeout: how long a presented value stays before it auto-clears.
    init(clearedValue: Value, timeout: Duration) {
        self.value = clearedValue
        self.clearedValue = clearedValue
        self.timeout = timeout
    }

    func present(_ newValue: Value) {
        value = newValue
        trigger += 1
        clearTask?.cancel()
        let timeout = self.timeout
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled else { return }
            value = clearedValue
        }
    }

    func clear() {
        value = clearedValue
        clearTask?.cancel()
        clearTask = nil
    }
}
