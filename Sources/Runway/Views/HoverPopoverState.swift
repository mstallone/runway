import Foundation

/// Coordinates a hover-revealed popover (usage trend, model breakdown, rate-limit resets): opens
/// after a short dwell over the inline row and closes after a brief grace once the cursor leaves
/// both row and popover. Reference type so a SwiftUI view can bind `isPresented` from `@State`.
@MainActor
@Observable
final class HoverPopoverState {
    var isPresented = false {
        didSet {
            if isPresented, !oldValue {
                presentationID = UUID()
            }
        }
    }

    /// Fresh identity minted each time `isPresented` flips from false to true so `HoverCardPresenter`
    /// keeps in-card `@State` alive across live data updates and resets it cleanly on reopen.
    @ObservationIgnored private(set) var presentationID = UUID()

    /// Every live coordinator, so the menu-bar panel's close path can dismiss any open hover popover —
    /// the dashboard view tree (and this `@State`) survives the panel's `orderOut`, so `.onDisappear`
    /// alone wouldn't fire and the popover could orphan or re-show on the next open.
    @ObservationIgnored private static let live = NSHashTable<HoverPopoverState>.weakObjects()

    static func dismissAll() {
        for state in live.allObjects { state.dismiss() }
        HoverCardPresenter.shared.dismissAll()
    }

    /// Observed inline-hover flag for driving hover highlights. Cleared in `dismiss()` so panel
    /// `orderOut` (which retains the SwiftUI tree) never leaves a chip highlighted on reopen.
    private(set) var overInline = false
    @ObservationIgnored private var overDetail = false
    /// Pins the popover open across multi-step interactions (such as reset claims) so cursor slips
    /// and intermediate data refreshes do not tear it down; `dismiss()` on panel close still wins.
    @ObservationIgnored private var pinned = false
    var isPinned: Bool { pinned }
    @ObservationIgnored private var showTask: Task<Void, Never>?
    @ObservationIgnored private var hideTask: Task<Void, Never>?

    /// 400ms reveal matches the app's hover-tooltip dwell (see `HoverTooltip`), so the popover opens on
    /// the same deliberate intent as every other hover affordance; 180ms grace lets the cursor cross
    /// from the row into the popover without it closing. Injectable so tests drive it without sleeps.
    private let revealDelay: Duration
    private let hideGrace: Duration

    init(revealDelay: Duration = .milliseconds(400), hideGrace: Duration = .milliseconds(180)) {
        self.revealDelay = revealDelay
        self.hideGrace = hideGrace
        Self.live.add(self)
    }

    func inlineHover(_ active: Bool) {
        // `onContinuousHover` fires every pointer-move frame; only mutate on a real transition so the
        // now-observed `overInline` doesn't post a change notification on every frame of a hover.
        if overInline != active { overInline = active }
        active ? scheduleShow() : scheduleHide()
    }

    func detailHover(_ inside: Bool) {
        overDetail = inside
        if inside { hideTask?.cancel(); hideTask = nil } else { scheduleHide() }
    }

    /// Pin (or unpin) the popover open across a deliberate in-popover interaction. Pinning cancels any
    /// pending hide; unpinning re-arms the normal hover-out grace so it closes once the cursor is away.
    func setPinned(_ active: Bool) {
        guard pinned != active else { return }
        pinned = active
        if active { hideTask?.cancel(); hideTask = nil } else { scheduleHide() }
    }

    /// Force the popover shut (popover/dashboard teardown), so it can't orphan on screen.
    func dismiss() {
        showTask?.cancel(); showTask = nil
        hideTask?.cancel(); hideTask = nil
        overInline = false
        overDetail = false
        pinned = false
        isPresented = false
    }

    private func scheduleShow() {
        hideTask?.cancel(); hideTask = nil
        guard !isPresented, showTask == nil else { return }
        let delay = revealDelay
        showTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            if overInline { isPresented = true }
            showTask = nil
        }
    }

    private func scheduleHide() {
        guard !pinned else { return }   // a pinned popover ignores hover-out until it's unpinned
        showTask?.cancel(); showTask = nil
        hideTask?.cancel()
        let delay = hideGrace
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            if !overInline, !overDetail, !pinned { isPresented = false }
            hideTask = nil
        }
    }
}
