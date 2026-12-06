import AppKit

/// Pre-warms the menu-bar panel during idle time after launch so the first open renders at warm speed.
///
/// Runs two invisible passes (offscreen raster via `cacheDisplay` plus an alpha-0 order-front/out to
/// materialize the window server surface, fonts, materials, and layers): an early pass at +2s for
/// one-time costs, and a second pass after the initial refresh batch settles. Skipped once the panel
/// has been opened for real via `noteOpened()`.
@MainActor
final class PanelPrewarmer {
    private let panel: NSPanel
    private let hostView: NSView
    private let heightController: PanelHeightController
    /// The status button's screen rect at warm-up time, or nil when the button is unavailable.
    private let anchorRect: () -> NSRect?
    /// Whether any provider refresh is still in flight — the second pass waits these out (bounded)
    /// so it warms the content the launch batch actually delivered.
    private let isRefreshInFlight: () -> Bool
    private var hasOpened = false
    private var warmupTask: Task<Void, Never>?

    init(
        panel: NSPanel,
        hostView: NSView,
        heightController: PanelHeightController,
        anchorRect: @escaping () -> NSRect?,
        isRefreshInFlight: @escaping () -> Bool
    ) {
        self.panel = panel
        self.hostView = hostView
        self.heightController = heightController
        self.anchorRect = anchorRect
        self.isRefreshInFlight = isRefreshInFlight
    }

    /// Called from the real open path: any later warm-up pass would render content the open
    /// already warmed, which is pure main-actor waste.
    func noteOpened() {
        hasOpened = true
        warmupTask?.cancel()
        warmupTask = nil
    }

    /// Schedules the two warm-up passes. RUNWAY_UI_PROFILE_COLD=1 disables them so the harness can
    /// measure the true cold path (without it, the scripted "cold open" measures the shipped
    /// first-click experience — see docs/debugging.md).
    func scheduleWarmups() {
        guard ProcessInfo.processInfo.environment["RUNWAY_UI_PROFILE_COLD"] != "1" else { return }
        warmupTask?.cancel()
        warmupTask = Task { @MainActor [weak self] in
            // Absolute offsets from launch, not sequential sleeps: the follow-up must key off
            // launch time, not off however long the first pass took.
            let launch = ContinuousClock.now
            try? await Task.sleep(until: launch + .seconds(2), clock: .continuous)
            guard let self, !Task.isCancelled, !self.hasOpened, !self.panel.isVisible else { return }
            self.prewarm()

            // Second pass: wait at least +12s and until in-flight launch refreshes finish (capped at
            // +60s so a hung provider cannot defer prewarming indefinitely).
            try? await Task.sleep(until: launch + .seconds(12), clock: .continuous)
            guard !Task.isCancelled, !self.hasOpened else { return }
            while !Task.isCancelled, !self.hasOpened, self.isRefreshInFlight(),
                  ContinuousClock.now < launch + .seconds(60) {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled, !self.hasOpened, !self.panel.isVisible else { return }
            self.prewarm()
        }
    }

    /// One invisible warm-up pass over everything the first open would otherwise pay for the first
    /// time: the real opening frame, a full layout at it, an offscreen raster (fonts, materials,
    /// layer construction), and the window server's panel materialization.
    private func prewarm() {
        UIProfiler.measure("prewarm.render") {
            // Anchor at the real opening frame first — warming up at the setup-time default frame
            // leaves the first open re-laying-out everything at the actual anchor size anyway.
            if let buttonRect = anchorRect() {
                heightController.prepareForOpening(below: buttonRect)
            }
            hostView.layoutSubtreeIfNeeded()
            if let rep = hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds) {
                hostView.cacheDisplay(in: hostView.bounds, to: rep)
            }
            // First-ever ordering makes the window server create the panel (~30ms billed to the
            // first open otherwise). Do it invisibly: alpha 0, no key, straight back out. The real
            // open runs `prepareForOpening` again, so no anchor state leaks from here.
            let alpha = panel.alphaValue
            panel.alphaValue = 0
            panel.orderFront(nil)
            panel.orderOut(nil)
            panel.alphaValue = alpha
            heightController.finishClosing()
        }
    }
}
