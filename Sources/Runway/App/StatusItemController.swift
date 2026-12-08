import AppKit
import KeyboardShortcuts
import QuartzCore
import SwiftUI

/// Borderless, non-activating panel that can become key immediately on order-front without waiting
/// for asynchronous `LSUIElement` app activation, so keyboard input works on the first keystroke.
class MenuBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        let configuredLevel = level
        super.makeKeyAndOrderFront(sender)
        // AppKit on macOS 27 can reset a non-activating panel's window level back to `.normal`
        // inside `makeKeyAndOrderFront`, opening the dashboard behind other apps' windows.
        level = configuredLevel
    }

    override func orderFront(_ sender: Any?) {
        let configuredLevel = level
        super.orderFront(sender)
        level = configuredLevel
    }
}

/// Owns the menu-bar `NSStatusItem` and dashboard `NSPanel`, providing a reliable key window for
/// text input and direct programmatic show/hide for the global shortcut.
@MainActor
final class StatusItemController: NSObject {
    private let container: AppContainer
    private let statusItem: NSStatusItem
    /// Native tooltip registrations over the flattened Text strip. They live on the existing status
    /// button and therefore do not split or intercept its whole-item click target.
    private let toolTipCoordinator: StatusItemToolTipCoordinator
    /// Owns the menu-bar strip render loop. Its apply closure captures the `NSStatusItem` directly
    /// (which never retains the controller), so this can be a plain non-optional `let`.
    private let imageUpdater: StatusItemImageUpdater
    private let panel: MenuBarPanel
    private let heightController: PanelHeightController
    private lazy var outsideClickMonitor = PanelOutsideClickMonitor(
        panel: panel,
        statusItem: statusItem,
        isMorphing: { [weak self] in self?.heightController.isMorphing ?? false },
        visualHeight: { [weak self] in self?.heightController.visualHeight ?? 0 },
        onInsidePanelClick: { [weak self] in
            self?.clearStrayFocus()
            HoverPopoverState.dismissAll()
        },
        onDismiss: { [weak self] in self?.hidePanel() }
    )
    /// Keeps the app reachable when the menu bar overflows and macOS parks the status item under
    /// the notch: first tries to move the item back into the visible menu bar, and if that doesn't
    /// stick, shows a surrogate pill at the nearest visible notch edge that opens the dashboard.
    private lazy var occlusionMonitor = StatusItemOcclusionMonitor(
        statusItem: statusItem,
        userPresence: container.userPresence,
        onActivate: { [weak self] in
            self?.container.layout.screen = .dashboard
            self?.showPopover()
        },
        onRescue: { [weak self] _ in
            self?.repositionStatusItemRightOfNotch()
        }
    )
    /// Invisible first-open warm-up passes (layout, raster, window materialization) — the whole
    /// lifecycle lives in `PanelPrewarmer`; this controller only reports the first real open.
    private lazy var prewarmer = PanelPrewarmer(
        panel: panel,
        hostView: hostingController.view,
        heightController: heightController,
        anchorRect: { [weak self] in
            guard let button = self?.statusItem.button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        },
        isRefreshInFlight: { [weak self] in
            guard let store = self?.container.dataStore else { return false }
            return store.isPreparingInteractiveRefresh || !store.refreshingProviderIDs.isEmpty
        }
    )
    private let hostingController: NSHostingController<AnyView>
    /// Owns the standalone Settings window (created lazily on first open, torn down on close).
    private let settingsWindow: SettingsWindowController
    /// Owns the standalone Memory Explorer window (same lazy-build, teardown-on-close lifecycle).
    private let memoryWindow: MemoryWindowController
    /// The panel's backdrop: an opaque tray by default, swapped to a behind-window vibrancy view when
    /// the transparency style is non-opaque. Built once and toggled, so it can't race the style observer.
    private let backdrop = PopoverBackdropView(cornerRadius: StatusItemController.cornerRadius)
    /// Token for the appearance-change observer; held to follow the documented removal pattern.
    private var appearanceObserver: NSObjectProtocol?
    /// Monotonic counter cancelling any deferred hidden-settle work if the panel reopens first.
    private var hideSettleGeneration: UInt64 = 0
    /// Corner radius of the panel surface; tuned to read like a system menu-bar popover. Shared with
    /// `DashboardView`, whose clip rounds the animated visual panel to the same shape.
    static let cornerRadius: CGFloat = 13

    init(container: AppContainer, updater: UpdaterController) {
        self.container = container
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // A stable autosave name, assigned before anything reads it: AppKit's auto-generated names
        // ("Item-0") are not guaranteed stable across launches, and the notch rescue
        // (`repositionStatusItemRightOfNotch`) works by rewriting this name's preferred-position
        // default — without a deliberate name the rescue would silently never stick.
        statusItem.autosaveName = "runway.statusItem"
        self.statusItem = statusItem
        let toolTipCoordinator = StatusItemToolTipCoordinator()
        self.toolTipCoordinator = toolTipCoordinator
        // Captures the status item rather than `self` to avoid a retain cycle and init-order issues;
        // the button is resolved lazily on each apply.
        self.imageUpdater = StatusItemImageUpdater(container: container) { presentation in
            guard let button = statusItem.button else { return false }
            button.image = presentation.image
            toolTipCoordinator.apply(
                presentation.toolTipRegions,
                imageSize: presentation.image.size,
                to: button
            )
            return true
        }

        let hosting = NSHostingController(
            rootView: AnyView(
                DashboardView()
                    .environment(container)
                    .environment(container.layout)
                    .environment(container.dataStore)
                    .environment(container.transparency)
                    .environment(container.clock)
                    .environment(updater)
            )
        )
        // The host view fills the window — a fixed-size transparent canvas while open. SwiftUI
        // measures each screen and animates the visual panel inside it; content scrolls only when
        // that height reaches the available-screen limit.
        self.hostingController = hosting

        let panel = MenuBarPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: PanelHeightController.panelWidth,
                height: PanelHeightController.defaultHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.panel = panel
        self.heightController = PanelHeightController(panel: panel) { container.layout.screen }
        self.settingsWindow = SettingsWindowController(container: container, updater: updater)
        self.memoryWindow = MemoryWindowController(accounts: container.accounts)

        super.init()

        configurePanel()
        configureStatusItem()
        imageUpdater.update()
        applyTransparency()

        appearanceObserver = NotificationCenter.default.addObserver(
            forName: AppearanceSetting.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.panel.appearance = AppearanceSetting.current.nsAppearance
            }
        }
        // Registered once here; the controller lives for the app's whole life.
        KeyboardShortcuts.onKeyUp(for: .togglePopover) { [weak self] in
            AppLog.info(.statusItem, "Global shortcut fired; toggling popover")
            self?.togglePopover()
        }

        // Esc on the dashboard dismisses through the same code path as a status-item click.
        MenuBarPopover.dismissHandler = { [weak self] in
            self?.hidePanel()
        }
        MenuBarPopover.showHandler = { [weak self] in
            self?.container.layout.screen = .dashboard
            self?.showPopover()
        }
        // Settings entry points everywhere (gear menu, ⌘,, Customize cross-link, context menu) route
        // through this one chokepoint so they all close the popover and share the same window.
        SettingsWindowLink.openHandler = { [weak self] in
            self?.openSettings()
        }
        // Memory entry points (gear menu, context menu) share the same chokepoint discipline.
        MemoryWindowLink.openHandler = { [weak self] in
            self?.openMemory()
        }

        heightController.installBridge()
        if NotchGeometry.fallbackIsNeeded {
            occlusionMonitor.start()
        }
        heightController.onVisualHeightChange = { [weak self] height in
            guard let self, let bounds = self.panel.contentView?.bounds else { return }
            // AppKit y grows upward: the visual panel hugs the window's top edge, so the backdrop's
            // origin sits `height` below the container's top edge.
            self.backdrop.frame = NSRect(
                x: 0,
                y: bounds.height - height,
                width: bounds.width,
                height: height
            )
        }

        AppLog.info(.statusItem, "Status item ready (button: \(self.statusItem.button != nil), shortcut: \(KeyboardShortcuts.getShortcut(for: .togglePopover)?.description ?? "none"))")

        // Pre-warm the first open so the first click runs at warm speed (see `PanelPrewarmer`).
        prewarmer.scheduleWarmups()

        // UI profiling driver — inert unless RUNWAY_UI_PROFILE=1 (see UIProfiler / script/profile_ui.sh).
        UIProfiler.startDriverIfEnabled(
            open: { [weak self] in self?.showPopover() },
            close: { [weak self] in self?.hidePanel() },
            layout: container.layout,
            dataStore: container.dataStore
        )
        // Memory-window profiling driver — inert unless RUNWAY_UI_PROFILE_MEMORY=1
        // (see UIProfiler / script/profile_memory_ui.sh).
        UIProfiler.startMemoryDriverIfEnabled(
            open: { [weak self] in self?.openMemory() },
            close: { [weak self] in self?.memoryWindow.close() },
            store: { [weak self] in self?.memoryWindow.currentStore }
        )
    }

    // MARK: - Panel configuration

    private func configurePanel() {
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.isMovable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Pin the theme override (nil for System) so the menu bar's appearance doesn't win; tracked
        // live by `appearanceObserver`.
        panel.appearance = AppearanceSetting.current.nsAppearance

        let container = NSView()

        // `backdrop` renders the opaque tray (or behind-window vibrancy when translucent) behind
        // SwiftUI's host view; see `PopoverBackdropView`.
        let host = hostingController.view
        host.translatesAutoresizingMaskIntoConstraints = false
        host.wantsLayer = true
        // The window (and so this host) only ever changes size while hidden, between opens — morphs
        // animate the SwiftUI visual panel inside it — so no resize redraw policy is needed. The layer
        // mask is a backstop at the window bounds; the panel's own corners come from SwiftUI's clip.
        host.layer?.cornerRadius = Self.cornerRadius
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true

        container.addSubview(backdrop)
        container.addSubview(host, positioned: .above, relativeTo: backdrop)
        // Position `backdrop` with direct frame assignment rather than Auto Layout: updating a
        // constraint every morph frame triggers the shared layout engine hosting SwiftUI, whereas
        // setting the frame dirties only the backdrop subtree.
        backdrop.translatesAutoresizingMaskIntoConstraints = true
        backdrop.autoresizingMask = []
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        // A plain container VC owns the backdrop; the hosting controller is its child so SwiftUI gets
        // a proper view-controller hierarchy. Panel placement and height live in `heightController`.
        let rootVC = NSViewController()
        rootVC.view = container
        rootVC.addChild(hostingController)
        panel.contentViewController = rootVC
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusButtonClicked)
        // Left-click toggles the popover; right-click (or control-click) drops the context menu.
        // Both arrive through `statusButtonClicked`, which branches on the triggering event.
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    /// Rescues a notch-hidden status item by rewriting its `NSStatusItem Preferred Position` default
    /// and bouncing `autosaveName` so AppKit re-reads it. If macOS ignores the rewrite, the
    /// occlusion monitor's follow-up check falls back to the surrogate pill.
    private func repositionStatusItemRightOfNotch() {
        guard
            let button = statusItem.button,
            let window = button.window,
            let screen = window.screen,
            let notch = NotchGeometry.notchRect(of: screen)
        else { return }
        let itemWidth = max(button.bounds.width, 24)
        // Preferred position ≈ distance from the screen's right edge to the item's right edge.
        // Target: the item's left edge lands just right of the notch.
        let offset = screen.frame.maxX - notch.maxX - itemWidth - 12
        guard offset > 0 else { return }
        // `autosaveName` is an IUO; interpolating it directly would write a key literally named
        // "… Optional(\"Item-0\")" that AppKit never reads. It is assigned at creation, so this
        // guard is a can't-happen backstop — but if it ever fires, say so instead of silently
        // skipping the advertised rescue.
        guard let name = statusItem.autosaveName else {
            AppLog.warn(.statusItem, "Notch rescue skipped: status item has no autosave name")
            return
        }
        UserDefaults.standard.set(
            Double(offset),
            forKey: "NSStatusItem Preferred Position \(name)"
        )
        // AppKit only reads a preferred position when an autosave name is assigned (toggling
        // `isVisible` re-adds the item at its old spot). Bounce through a scratch name and back:
        // assigning the original name again makes AppKit look up — and move to — the position
        // just written. The scratch key is removed so it can't shadow anything later.
        statusItem.autosaveName = "\(name).rescue"
        statusItem.autosaveName = name
        UserDefaults.standard.removeObject(forKey: "NSStatusItem Preferred Position \(name).rescue")
        // The bounce can rebuild the button; re-attach click handling and repaint the strip. The
        // rebuilt button lost its image, so force past the unchanged-presentation gate.
        configureStatusItem()
        imageUpdater.forceNextApply()
        imageUpdater.update()
        AppLog.warn(
            .statusItem,
            "Status item was behind the notch; repositioned to \(Int(offset))pt from the right edge"
        )
    }

    // MARK: - Transparency

    /// True once `applyTransparency()` has run at launch, so later style changes animate (the first
    /// apply must not fade in from nothing).
    private var hasAppliedTransparency = false

    /// Applies `container.transparency.effectiveStyle` and re-arms one-shot observation tracking.
    /// Post-launch updates animate window alpha and backdrop crossfade together over 0.55s to match
    /// SwiftUI's transition.
    private func applyTransparency() {
        let style = withObservationTracking {
            container.transparency.effectiveStyle
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.applyTransparency()
            }
        }
        let mode: PopoverBackdropView.Mode = style.surfaceTreatment == .opaque ? .opaque : .translucent
        if hasAppliedTransparency {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.55
                context.allowsImplicitAnimation = true
                panel.animator().alphaValue = style.windowAlpha
                backdrop.setMode(mode, animated: true)
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    self?.backdrop.finishTransition()
                }
            })
        } else {
            hasAppliedTransparency = true
            panel.alphaValue = style.windowAlpha
            backdrop.setMode(mode, animated: false)
        }
        // Shadow isn't animatable; set it directly (the crossfade masks the change).
        panel.hasShadow = style.wantsShadow
        panel.invalidateShadow()
    }

    // MARK: - Show / hide

    @objc private func statusButtonClicked() {
        let event = NSApp.currentEvent
        let isContextClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isContextClick {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    /// Right-click / control-click on the status item: a native menu mirroring the Settings, Memory,
    /// and Quit items in the popover footer's gear options menu (same titles, symbols, and ⌘ shortcuts). Assigning
    /// `statusItem.menu` for the span of one `performClick` shows the menu anchored under the item and
    /// highlights the button, then clearing it restores the left-click toggle behavior.
    private func showContextMenu() {
        // The context menu is a distinct gesture from the left-click popover: close an open panel
        // first so the menu opens over a clean state (no leftover button highlight, no live
        // outside-click monitors racing the menu's own modal tracking).
        if panel.isVisible { hidePanel() }

        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "Settings", systemSymbol: "gearshape", keyEquivalent: ",") { [weak self] in
            self?.openSettings()
        })
        menu.addItem(ClosureMenuItem(title: "Memory", systemSymbol: "brain", keyEquivalent: "m") { [weak self] in
            self?.openMemory()
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Quit Runway", systemSymbol: "power", keyEquivalent: "q") {
            NSApplication.shared.terminate(nil)
        })

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// Opens the standalone Settings window. The popover closes first: the Settings window activates
    /// the app and takes key, so leaving the transient panel up would just have the outside-click
    /// monitor dismiss it a beat later anyway — closing it here makes the hand-off deliberate.
    private func openSettings() {
        if panel.isVisible { hidePanel() }
        settingsWindow.show()
    }

    /// Opens the standalone Memory window. Same hand-off as `openSettings()`: the window activates
    /// the app and takes key, so the transient panel closes first instead of waiting for the
    /// outside-click monitor to dismiss it a beat later.
    private func openMemory() {
        if panel.isVisible { hidePanel() }
        memoryWindow.show()
    }

    func togglePopover() {
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    /// Opens the dashboard panel without toggling it shut when already visible — used when an external
    /// trigger (a tapped pace notification) should surface the popover.
    func showPopover() {
        if panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            statusItem.button?.highlight(true)
            return
        }
        showPanel()
    }

    private func showPanel() {
        let openStart = CFAbsoluteTimeGetCurrent()
        prewarmer.noteOpened()
        guard let button = statusItem.button, let buttonWindow = button.window else {
            AppLog.error(.statusItem, "Cannot show panel: status item has no button")
            return
        }
        container.userPresence.noteUserInteraction()
        hideSettleGeneration &+= 1
        let buttonRectOnScreen = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        // A button parked under the notch is no anchor: the panel would open centered below the
        // notch, seemingly out of nowhere. Anchor at the nearest visible notch edge instead.
        var anchorRect = buttonRectOnScreen
        if NotchGeometry.fallbackIsNeeded,
           let screen = buttonWindow.screen,
           let notch = NotchGeometry.notchRect(of: screen),
           let occlusion = NotchGeometry.occlusion(of: buttonRectOnScreen, notch: notch),
           occlusion.isEffectivelyHidden {
            anchorRect = NotchGeometry.panelAnchorRect(
                for: occlusion,
                buttonRect: buttonRectOnScreen,
                panelWidth: PanelHeightController.panelWidth
            )
            AppLog.warn(.statusItem, "Status item is behind the notch; anchoring the panel at x=\(Int(anchorRect.minX))")
        }
        // The pill and the panel share the same anchor; showing both stacks them.
        occlusionMonitor.setSuppressed(true)
        // Record the display before changing the visibility signal. That signal makes SwiftUI
        // immediately clamp the measured height; without the display anchor the clamp falls back to
        // the fixed opening guess, making large and small displays open at the same height.
        UIProfiler.measure("open.prepareForOpening") {
            heightController.prepareForOpening(below: anchorRect)
        }
        // Mark the popover on-screen before laying out, so the egg's animation loops mount their
        // `TimelineView` clocks in time for the first displayed frame. Read by the SwiftUI egg via
        // `\.popoverIsVisible`; a closed popover keeps the loops unmounted, so a left-on egg costs no CPU.
        UIProfiler.measure("open.setPopoverShown") {
            container.transparency.setPopoverShown(true)
        }
        // Start the shared clock before layout so the pre-show pass renders fresh countdown/reset
        // text (the stamp in `start()` is what re-renders any row whose time went stale while closed).
        container.clock.start()

        // Lay the content out first so the panel opens at the right size (no first-frame flash).
        UIProfiler.measure("open.layoutSubtree") {
            hostingController.view.layoutSubtreeIfNeeded()
        }
        heightController.flushPendingShadowInvalidation()

        // `canBecomeKey` + `.nonactivatingPanel` makes this key without activating the app — no
        // activation race, so the dashboard receives keys on the first try.
        UIProfiler.measure("open.orderFront") {
            panel.makeKeyAndOrderFront(nil)
        }
        if UIProfiler.enabled {
            UIProfiler.mark("open.syncTotal: \(String(format: "%.2f", (CFAbsoluteTimeGetCurrent() - openStart) * 1000))ms")
            // Fires after the open transaction commits to the window server, tracking first-frame
            // presentation more accurately than a bare main-queue hop.
            CATransaction.setCompletionBlock {
                UIProfiler.mark("open.toFirstFrame: \(String(format: "%.2f", (CFAbsoluteTimeGetCurrent() - openStart) * 1000))ms")
            }
        }
        // Becoming key, AppKit auto-focuses the first control in the key-view loop (the first row's
        // Used/Left toggle) when system Keyboard Navigation is on — so the popover would open with a
        // stray focus ring nobody asked for. Drop it; keyboard nav still works (it rides a local key
        // monitor, not first responder), and Tab from here focuses the first control as expected.
        clearStrayFocus()
        button.highlight(true)
        outsideClickMonitor.start()
    }

    private func hidePanel() {
        // `panel.hidesOnDeactivate` is false, so `hidePanel()` is the sole hide path; guarding on
        // `isVisible` makes redundant dismiss paths idempotent.
        guard panel.isVisible else { return }
        hideSettleGeneration &+= 1
        let settleGeneration = hideSettleGeneration
        let closeStart = CFAbsoluteTimeGetCurrent()
        defer {
            if UIProfiler.enabled {
                UIProfiler.mark("close.syncTotal: \(String(format: "%.2f", (CFAbsoluteTimeGetCurrent() - closeStart) * 1000))ms")
            }
        }
        // The popover's SwiftUI tree survives `orderOut`, so a tooltip the cursor was resting on gets
        // no hover-exit and would orphan on screen — clear it here, the one chokepoint every close hits.
        // The Usage Trend hover popover is on the same survives-orderOut footing, so dismiss it too.
        HoverTooltips.dismissAll()
        HoverPopoverState.dismissAll()
        // Provider cards live in the same retained SwiftUI tree. Expansion is only for the current
        // open-panel session, so every close path collapses all cards before the next reopen.
        container.layout.collapseExpandedProviders()
        // Same survival problem for keyboard focus: a clicked plain-styled control (a row's Used/Left
        // or reset toggle) stays first responder, so its focus ring would reopen with the popover as a
        // stray blue outline. Drop it on close so every reopen starts unfocused.
        clearStrayFocus()
        // Save while the closing screen is still current; the authoritative SwiftUI close reset runs
        // afterward.
        heightController.saveBeforeClosing()
        // Closing: drop the on-screen flag so the egg's animation loops unmount their `TimelineView`
        // clocks and stop ticking — the whole point of the gate (no CPU while the egg is left on but the
        // popover is hidden). This is the authoritative hide signal, flipped synchronously with `orderOut`.
        container.transparency.setPopoverShown(false)
        container.clock.stop()
        panel.orderOut(nil)
        outsideClickMonitor.stop()
        statusItem.button?.highlight(false)
        // Re-evaluate occlusion now that the panel is gone (brings the pill back if still hidden).
        occlusionMonitor.setSuppressed(false)
        // Flush close-time SwiftUI updates (card collapse, scroll/height/screen resets) on the next
        // runloop turn so `panel.orderOut(nil)` commits immediately without blocking dismissal.
        // Guarded by `hideSettleGeneration` so an immediate reopen skips the stale settle.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hideSettleGeneration == settleGeneration, !self.panel.isVisible else {
                return
            }
            self.hostingController.view.layoutSubtreeIfNeeded()
            self.heightController.saveAfterHiddenSettle()
            self.heightController.finishClosing()
        }
    }

    /// Drops keyboard focus inside the panel so a clicked plain-styled control (a metric row's
    /// Used/Left + reset toggles) doesn't keep the system focus ring lingering as a stray outline:
    /// AppKit leaves the control first responder until focus moves, which a click on empty space or a
    /// close otherwise never does. Skips a live text field / shortcut recorder, whose focus is the
    /// user's intent — mirrors the `NSText` guard `PopoverKeyReader` uses for the same reason.
    private func clearStrayFocus() {
        guard !ShortcutRecorderField.isRecordingActive,
              !(panel.firstResponder is NSText) else { return }
        panel.makeFirstResponder(nil)
    }

}
