import SwiftUI
import os

/// Drives the AppKit backdrop height and window shadow on SwiftUI's animation clock by forwarding
/// per-frame `animatableData` values (and non-animated updates via `effectValue`) through
/// `PanelHeightBridge`. Skips `0` until height is established. Implemented as an identity
/// `GeometryEffect` rather than a `ViewModifier` to avoid `@MainActor` inference on `Animatable.animatableData`.
struct PanelHeightModifier: GeometryEffect {
    var height: CGFloat

    var animatableData: CGFloat {
        get { height }
        set {
            height = newValue
            PanelHeightBridge.push(newValue)
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        PanelHeightBridge.push(height)
        return ProjectionTransform()
    }
}

/// Forwards interpolated heights from the nonisolated `Animatable` setter to the `@MainActor` panel
/// controller. Main-thread pushes apply synchronously in the same transaction as SwiftUI's frame
/// (safe because the apply path only sets the frame on a constraint-free sibling view and
/// invalidates the window shadow, never re-entering layout) so the AppKit backdrop never lags by a
/// frame; off-main pushes fall back to a coalesced main-queue hop.
enum PanelHeightBridge {
    private struct State {
        var generation = 0
        var pendingHeight: CGFloat?
        var isScheduled = false
        /// The last height pushed. `effectValue` re-pushes the current height on every re-render of
        /// the popover root — including renders where nothing moved — and dropping those duplicates
        /// keeps the synchronous path from re-applying identical frames.
        var lastPushed: CGFloat?
    }

    /// Bumped on every panel open and close. A queued height is applied only if the generation is
    /// unchanged between when it was scheduled and when it runs — so a spring morph in flight when the
    /// panel closes can never resize a hidden, or a freshly reopened, panel with a stale height (the
    /// async hops are otherwise un-cancellable). `OSAllocatedUnfairLock` so the nonisolated `push` and
    /// the main-actor `invalidate` can touch it safely.
    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// Invalidate every in-flight height. Call on panel open and close.
    nonisolated static func invalidate() {
        state.withLock {
            $0.generation += 1
            $0.pendingHeight = nil
            $0.isScheduled = false
            $0.lastPushed = nil
        }
    }

    /// Decision made atomically under the lock (duplicate check, sync supersede, or off-main queue)
    /// so a preempted off-main push cannot overwrite a newer synchronous apply.
    private enum PushAction {
        case drop
        case applyNow
        case schedule(generation: Int)
    }

    nonisolated static func push(_ height: CGFloat) {
        guard height > 0 else { return }
        let isMain = Thread.isMainThread
        let action = state.withLock { state -> PushAction in
            guard height != state.lastPushed else { return .drop }
            state.lastPushed = height
            if isMain {
                // A synchronous apply supersedes any height still queued by the off-main safety net —
                // its hop drains this slot when it runs, so clearing it here keeps a stale older
                // height from being applied after the newer one.
                state.pendingHeight = nil
                return .applyNow
            }
            state.pendingHeight = height
            guard !state.isScheduled else { return .drop }
            state.isScheduled = true
            return .schedule(generation: state.generation)
        }
        // Normal path: same thread, same transaction — the backdrop commits with this exact frame.
        guard case .schedule(let scheduled) = action else {
            if case .applyNow = action {
                MainActor.assumeIsolated {
                    MenuBarPopover.applyHeight?(height)
                }
            }
            return
        }
        DispatchQueue.main.async {
            let height = state.withLock { state -> CGFloat? in
                guard state.generation == scheduled else { return nil }
                let height = state.pendingHeight
                state.pendingHeight = nil
                state.isScheduled = false
                return height
            }
            guard let height else { return }
            MainActor.assumeIsolated {
                MenuBarPopover.applyHeight?(height)
            }
        }
    }
}

extension View {
    /// Make the panel's AppKit backing (backdrop + shadow) follow `height` on SwiftUI's animation
    /// clock. Attach at the body root, outside any `.animation(nil, …)` scope, so the height rides the
    /// active spring.
    func drivesPanelHeight(_ height: CGFloat) -> some View {
        modifier(PanelHeightModifier(height: height))
    }
}
