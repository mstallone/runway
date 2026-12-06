import AppKit

/// Force Touch trackpad haptics for drag-reorder commits (silent no-op on hardware without one).
/// Fire only on drag snaps, never on click actions (Force Touch clicks already produce their own
/// press/release pulses).
@MainActor
enum Haptics {
    /// Minimum spacing between single `.levelChange` pulses so rapid slot-crossings during a drag
    /// do not blur into a buzz. `.alignment` is imperceptible, double pulses do not fuse on
    /// hardware, and anything stronger requires private APIs.
    private static let minimumSnapInterval: TimeInterval = 0.12
    private static var lastSnapAt: TimeInterval = 0

    static func snap() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSnapAt >= minimumSnapInterval else { return }
        lastSnapAt = now

        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}
