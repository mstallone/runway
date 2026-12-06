import Foundation

/// Immutable capture of user-editable layout state stored on the undo stack.
/// Restoring the full snapshot keeps order, visibility, and pins in sync.
struct LayoutSnapshot: Equatable {
    let placed: [PlacedWidget]
    let providerOrder: [String]
    let metricOrderByProvider: [String: [String]]
    let pinnedMetricIDs: Set<String>
    let expandedMetricIDs: Set<String>
    let defaultExpandedOnEnableIDs: Set<String>
}

/// Bounded, session-scoped undo stack of `LayoutSnapshot` values backing ⌘Z in `LayoutStore`.
struct LayoutUndoHistory {
    static let maxDepth = 40

    private(set) var snapshots: [LayoutSnapshot] = []

    var canUndo: Bool { !snapshots.isEmpty }

    /// Push a pre-change snapshot as the newest undo step, dropping the oldest once the cap is reached.
    mutating func record(_ snapshot: LayoutSnapshot) {
        snapshots.append(snapshot)
        if snapshots.count > Self.maxDepth {
            snapshots.removeFirst(snapshots.count - Self.maxDepth)
        }
    }

    /// Pop the most recent snapshot to restore, or `nil` when there's nothing to undo.
    mutating func popLast() -> LayoutSnapshot? {
        snapshots.popLast()
    }

    /// Clears all recorded undo steps (for example after resetting the layout).
    mutating func clear() {
        snapshots.removeAll()
    }
}
