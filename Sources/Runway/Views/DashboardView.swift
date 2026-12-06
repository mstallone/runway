import SwiftUI

/// Root popover content: hosts the Dashboard and Customize screens between fixed chrome, auto-fits
/// the visual panel height to intrinsic scroll content (`PopoverScrollView` -> `PanelHeightCoordinator`),
/// and drives the AppKit backdrop via `drivesPanelHeight`. Screen switches play as a connected horizontal
/// push on `Motion.push`; the outgoing screen stays mounted offscreen at a frozen size so switching back
/// avoids a remount and height morphs do not re-layout the parked tree.
struct DashboardView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(PopoverTransparencyStore.self) private var transparency
    @Environment(UpdaterController.self) private var updater
    /// Reduce Motion: the screen-switch entrance keeps its (shortened) animation but loses its
    /// horizontal travel, so a mode switch reads as a quick fade-in-place instead of a slide.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reorderLift: ReorderLift?
    /// Visual panel height driven on SwiftUI's clock; `PanelHeightModifier` mirrors it frame-by-frame
    /// to the AppKit backdrop. `0` means not yet established (falls back to the opening height guess).
    @State private var animatedHeight: CGFloat = 0
    /// Whether `animatedHeight` has been seeded for this open; first seed snaps without animation.
    @State private var didEstablishHeight = false
    /// Deterministic per-screen height measurement and target clamping; this view owns the animation.
    @State private var heightCoordinator = PanelHeightCoordinator(
        topBarHeight: Self.topBarHeight,
        footerHeight: Self.footerHeight
    )
    /// Horizontal screen-switch slide: 0 shows the outgoing screen, 1 the incoming one. Drives the
    /// page offset so the screens slide between modes on one spring.
    @State private var slideProgress: CGFloat = 1
    /// The `layout.screenSlideID` whose slide has begun animating. Until it catches up to the store's
    /// id, a freshly-started transition pins to the outgoing screen so the first frame never flashes
    /// the destination.
    @State private var animatedSlideID = 0
    /// `layout.screenSlideID` whose push animation has completed. The parked page's `.disabled`
    /// keys off this rather than `isSliding`, because state-level `slideProgress` reaches `1`
    /// immediately on commit and would dim controls mid-exit.
    @State private var settledSlideID = 0
    /// Mounted pager pages (parked outgoing page first, if any), written atomically in the slide
    /// `onChange` so a mid-flight reversal never sees duplicate `ForEach` IDs. The outgoing page
    /// remains parked offscreen at its frozen size until popover close so switching back is mount-free.
    @State private var pages: [PagerPage] = []

    private struct PagerPage: Identifiable {
        let screen: PopoverScreen
        /// Pre-switch height for a parked outgoing page; `nil` marks the active page.
        let frozenHeight: CGFloat?
        var id: PopoverScreen { screen }
    }
    /// Reset to the top whenever the popover closes, so it never reopens mid-scroll.
    @State private var dashboardScrollPosition = ScrollPosition(edge: .top)
    /// Cached expanded-section height per provider composition (`expansionDeltaKey`), so caret toggles
    /// co-animate panel height in the same transaction as the row change.
    @State private var expansionDeltas: [String: CGFloat] = [:]
    /// Pending caret toggle awaiting settled measurement to learn its exact delta.
    @State private var pendingExpansion: (cacheKey: String, fromTarget: CGFloat, estimate: CGFloat)?
    /// Debounce task for measurement-driven re-targets (~2 quiet frames after the last change).
    @State private var measurementSettleTask: Task<Void, Never>?
    /// Deferred one-tick task that triggers the screen-slide spring; cancelled on supersede or close.
    @State private var slideTask: Task<Void, Never>?
    /// Explicit caret-morph-in-flight flag, cleared only when the settle lands, screen changes, or
    /// popover closes. Branching and delta learning key off this rather than `pendingExpansion` so
    /// rapid superseding toggles cannot learn from intermediate measurements.
    @State private var expansionSettling = false
    /// Active in-panel modal (`Rename Card` or `Reset All Customization?`), rendered inside the
    /// visual panel frame so its scrim and centering match the visible view height rather than the
    /// taller transparent window (see `PopoverModalOverlay`).
    @State private var activeModal: PopoverModal?
    @State private var renameDraft = ""
    /// The initial name seeded when the Rename modal opened, so confirming unchanged never writes
    /// a stale default even if a background refresh updates the derived name while the modal is open.
    @State private var renameSeed = ""
    /// Shared horizontal inset for dashboard content and fixed chrome.
    private static let outerPadding: CGFloat = 14
    /// Breathing room between the bottom of the scrolling content and the pinned footer. Kept small
    /// because the native scroll edge effect — not whitespace — provides the visual separation.
    private static let contentBottomGap: CGFloat = 12
    /// Footer content starts at the same standard padding as the provider containers.
    private static let footerHorizontalPadding: CGFloat = outerPadding
    private static let reorderSpace = "popoverReorderSpace"
    /// The popover keeps a fixed width while its compact layout auto-fits vertically.
    private static let popoverWidth: CGFloat = 320
    /// Fixed height of the Customize back nav bar — the bar pins itself to exactly this height.
    private static let topBarHeight: CGFloat = 44
    /// Fixed height of the footer bar (dashboard only; Customize shows none). Like the top bar, the
    /// footer is fixed-height chrome: the height coordinator sums this constant into each screen's
    /// morph target, and the footer bar pins itself to it.
    private static let footerHeight: CGFloat = 40
    /// Fallback entrance travel for the rare switch with no outgoing page to slide out beside the
    /// destination (no established height yet): a compact directional entrance still communicates
    /// hierarchy, and the popover surface fills the small uncovered strip while the page settles.
    /// With an outgoing page mounted the travel is the full panel width — see `screenEntranceOffset`.
    private static let screenEntranceDistance: CGFloat = 36

    var body: some View {
        modeBody
            .allowsHitTesting(activeModal == nil)
            .disabled(activeModal != nil)
            .accessibilityHidden(activeModal != nil)
            .frame(width: Self.popoverWidth)
            // The visual panel: exactly `animatedHeight` tall, growing and shrinking purely inside the
            // fixed-size window (see `PanelHeightController` — the window opens at the screen-clamped
            // maximum and never resizes while open). Footer and chrome pin to this frame's bottom.
            // Until the first measurement lands, the controller's remembered opening height stands in.
            .frame(
                height: animatedHeight > 0 ? animatedHeight : MenuBarPopover.openingHeight?(),
                alignment: .top
            )
            // Paint the page surface behind the panel's content (and its footer). Opaque by default so
            // the popover reads as one solid panel; under Increase Transparency / the egg it clears so
            // the behind-window backdrop (or party gradient) shows through. Inside the height frame so
            // it covers exactly the visual panel — never the window's transparent remainder.
            .background(PopoverSurface())
            // The easter egg's visuals hug the visual panel (and get clipped to its rounded shape
            // below), so party/drunk layers can't paint into the window's transparent remainder.
            .tooMuchTransparency(transparency.effectiveStyle)
            // Inside the clip below so a dragged chip clips at the panel's bottom edge rather than
            // painting into the window's transparent remainder. Top-aligned origin matches the
            // reorder coordinate space.
            .overlay(alignment: .topLeading) {
                if let reorderLift {
                    ReorderLiftPreview(lift: reorderLift)
                }
            }
            // Inside the height frame and rounded clip so the dimmed scrim matches the visible view
            // height and panel corners instead of spilling into the transparent window headroom below.
            .overlay {
                if let activeModal {
                    PopoverModalOverlay(
                        modal: activeModal,
                        renameDraft: $renameDraft,
                        onConfirmRename: commitRename,
                        onConfirmResetAll: confirmResetAll,
                        onCancel: dismissModal
                    )
                    // Identity outer transition + zIndex lets the inner scrim opacity and card
                    // scale transitions run independently on both insertion and removal.
                    .transition(.identity)
                    .zIndex(1)
                }
            }
            // Round the visual panel itself. The host layer's mask only rounds the window bounds, which
            // only coincide with the panel when the content happens to fill the whole window.
            .clipShape(RoundedRectangle(cornerRadius: StatusItemController.cornerRadius, style: .continuous))
            // Top-pin the panel in the window-filling root: the hosting view centers an undersized
            // root, so without this the panel would float mid-window.
            .frame(maxHeight: .infinity, alignment: .top)
            // Drive the backdrop's height on SwiftUI's clock. At the body root, outside `modeBody`'s
            // structural-animation suppression, so it can ride the active transition spring.
            .drivesPanelHeight(animatedHeight)
            // Record the slide progress each rendered frame (identity effect, no visual change):
            // a mid-flight reversal reads it to continue the push from where the pages visibly
            // are — see the slide `onChange` and `SlideProgressEffect`.
            .modifier(SlideProgressEffect(progress: slideProgress))
            .coordinateSpace(name: Self.reorderSpace)
            .background(
                // Esc backs out of Customize first; only from the dashboard does it close the
                // popover. Return opens Customize from the dashboard (the same affordance the
                // footer's gear options menu's Customize item carries) and returns to the
                // dashboard from Customize — matching Esc and the back navigation. Always
                // consumed, so a bare Return can't fall through and dismiss the popover.
                PopoverKeyReader(
                    onModalEscape: {
                        guard activeModal != nil else { return false }
                        dismissModal()
                        return true
                    },
                    onEscape: {
                        // From a provider's L2 detail, back out to the L1 list first; only from L1
                        // drop to the dashboard. Pressing Esc again from L1 closes the popover.
                        if layout.customizeProviderID != nil {
                            withAnimation(Motion.spring) { layout.customizeProviderID = nil }
                            return true
                        }
                        guard layout.screen != .dashboard else { return false }
                        withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
                        return true
                    },
                    onReturn: {
                        if let activeModal {
                            if case .renameCard(let cardID) = activeModal {
                                commitRename(cardID: cardID)
                            }
                            return true
                        }
                        // From a provider's L2 detail, back out to the L1 list first — matching Esc —
                        // so Return steps L2 → L1 → dashboard instead of jumping L2 → dashboard.
                        if layout.customizeProviderID != nil {
                            withAnimation(Motion.spring) { layout.customizeProviderID = nil }
                            return true
                        }
                        let target: PopoverScreen = layout.screen == .dashboard ? .customize : .dashboard
                        withAnimation(Motion.modeSwitch) { layout.screen = target }
                        return true
                    },
                    // ⌘, opens the standalone Settings window (closing the popover on the way, via
                    // the installed handler). Handled on this always-on monitor so it fires from
                    // every screen, and so the gear options menu's Settings item can carry ⌘, as a
                    // label without a second SwiftUI registration fighting it.
                    onSettings: {
                        SettingsWindowLink.open()
                        return true
                    },
                    // ⌘M opens the standalone Memory window — same arrangement as ⌘, above: the
                    // always-on monitor fires from every screen, and the gear options menu's Memory
                    // item carries ⌘M only as a label.
                    onMemory: {
                        MemoryWindowLink.open()
                        return true
                    },
                    // ⌘Q quits Runway while the lazy gear options menu is closed.
                    onQuit: {
                        NSApplication.shared.terminate(nil)
                        return true
                    },
                    // ⌘Z undoes the last customization change app-wide. Always consumed here because
                    // the monitor has already verified no text field is editing; returning false would
                    // trigger an AppKit beep on an empty undo stack.
                    onUndo: {
                        guard activeModal == nil else { return true }
                        guard layout.canUndo else { return true }
                        withAnimation(Motion.spring) { _ = layout.undo() }
                        return true
                    }
                )
            )
            // The controller already owns the exact show/hide moments. Reuse that signal here instead
            // of asking AppKit window notifications to rediscover the same state a second time.
            .onChange(of: transparency.popoverShown) { _, shown in
                guard shown else { return }
                // Re-seed height on reopen without animation; skip same-value writes to avoid
                // dirtying the height frame during the pre-show layout pass.
                if let target = heightCoordinator.target(for: layout.screen) {
                    didEstablishHeight = true
                    if abs(animatedHeight - target) > 0.5 { animatedHeight = target }
                }
            }
            // Key close-time reset on the monotonic close counter rather than `popoverShown == false`
            // so even a same-turn close -> reopen cannot coalesce away the reset.
            .onChange(of: transparency.popoverCloseCount) { _, _ in
                resetTransientState()
            }
            // A screen switch can tear the list down mid-drag, in which case the gesture's
            // `onEnded` never fires — clear the lift here or its overlay survives onto the new
            // screen.
            .onChange(of: layout.screen) {
                reorderLift = nil
                // A parked page stays mounted and never fires `onDisappear`, so dismiss active
                // hover tooltips and popovers explicitly.
                HoverTooltips.dismissAll()
                HoverPopoverState.dismissAll()
                // A caret morph can't outlive its screen: leaving the dashboard mid-settle must
                // not let Customize measurements learn a delta or take the caret debounce path.
                measurementSettleTask?.cancel()
                measurementSettleTask = nil
                pendingExpansion = nil
                expansionSettling = false
                // Dismiss any modal that no longer belongs to the destination screen.
                dropInvalidModal()
            }
            // Leaving Customize L2 (via back button, Esc, or Return) tears down the metric list
            // without firing `DragGesture.onEnded`, and leaving L1 into L2 must drop a pending
            // Reset All modal so the confirmation cannot reappear stale on return.
            .onChange(of: layout.customizeProviderID) {
                reorderLift = nil
                dropInvalidModal()
            }
            // Each screen switch mounts the destination at its directional entrance
            // (`slideProgress = 0`), then springs it to rest on the next runloop tick. Deferring the
            // animation one tick is what makes it animate — setting 0 then 1 in the same closure
            // collapses to a no-op (SwiftUI animates from the last *committed* value).
            .onChange(of: layout.screenSlideID) { _, id in
                guard id != 0, id != settledSlideID else { return }
                slideTask?.cancel()
                slideTask = nil
                // Hidden close-time reset back to dashboard: commit state synchronously and drop
                // any parked page without spawning a deferred animation task while hidden.
                guard transparency.popoverShown else {
                    animatedSlideID = id
                    settledSlideID = id
                    slideProgress = 1
                    SlideProgressBridge.push(1)
                    pages = [PagerPage(screen: layout.screen, frozenHeight: nil)]
                    if let target = heightCoordinator.target(for: layout.screen) {
                        didEstablishHeight = true
                        if abs(target - animatedHeight) > 0.5 { animatedHeight = target }
                    }
                    return
                }
                // Continue from the pages' rendered positions on a mid-flight reversal via the
                // progress bridge (a settled push reports 1, seeding 0).
                slideProgress = 1 - min(max(SlideProgressBridge.renderedProgress(), 0), 1)
                animatedSlideID = id
                // Park the outgoing screen at its currently presented height (not state-level
                // `animatedHeight`, which may already hold an interrupted push's target). Under
                // Reduce Motion, fade in place with only the active page mounted.
                let presentedHeight = MenuBarPopover.openingHeight?() ?? animatedHeight
                pages = reduceMotion || presentedHeight <= 0
                    ? [PagerPage(screen: layout.screen, frozenHeight: nil)]
                    : [
                        PagerPage(screen: layout.screenSlideFrom, frozenHeight: presentedHeight),
                        PagerPage(screen: layout.screen, frozenHeight: nil),
                    ]
                let destination = layout.screen
                slideTask = Task { @MainActor in
                    guard !Task.isCancelled, transparency.popoverShown, layout.screenSlideID == id else { return }
                    // Co-animate the entrance and height on one clock. The destination is usually
                    // mounted and measured by now; if it is not, keep the current opening height and
                    // establish the real target once its measurement lands.
                    let coTarget: CGFloat? = heightCoordinator.target(for: destination)
                        ?? (animatedHeight > 0 ? animatedHeight : nil)
                    if coTarget != nil { didEstablishHeight = true }
                    withAnimation(Motion.push, completionCriteria: .logicallyComplete) {
                        slideProgress = 1
                        if let coTarget { animatedHeight = coTarget }
                    } completion: {
                        guard transparency.popoverShown, layout.screenSlideID == id else { return }
                        // Keep the parked page mounted offscreen, and disable it only after the exit
                        // slide completes (see `.disabled` in `modeBody`).
                        settledSlideID = id
                        guard let target = heightCoordinator.target(for: layout.screen) else { return }
                        if !didEstablishHeight {
                            didEstablishHeight = true
                            animatedHeight = target
                        } else if abs(target - animatedHeight) > 1 {
                            withAnimation(Motion.push) { animatedHeight = target }
                        }
                    }
                }
            }
            // Re-target height on content changes. Caret unfolds emit per-frame intermediate
            // measurements, so they debounce until ~2 quiet frames before correcting and learning
            // the delta; ordinary content changes and hidden close walks apply immediately.
            .onChange(of: heightCoordinator.measuredIdeal[layout.screen]) { _, _ in
                guard let target = heightCoordinator.target(for: layout.screen) else { return }
                if !didEstablishHeight {
                    didEstablishHeight = true
                    animatedHeight = target
                } else if !transparency.popoverShown {
                    // Hidden close-time re-measure: snap directly without animating offscreen.
                    measurementSettleTask?.cancel()
                    measurementSettleTask = nil
                    if abs(target - animatedHeight) > 0.5 { animatedHeight = target }
                } else if !expansionSettling {
                    // Ordinary one-off content change: co-animate immediately without debounce.
                    measurementSettleTask?.cancel()
                    measurementSettleTask = nil
                    if !isSliding, abs(target - animatedHeight) > 1 {
                        withAnimation(Motion.spring) { animatedHeight = target }
                    }
                } else {
                    // Caret unfold in flight: its co-animate already set the estimated target, and
                    // every interpolated measurement until it settles is partial — wait for ~2
                    // quiet frames, then learn the exact delta and issue at most one correction.
                    measurementSettleTask?.cancel()
                    measurementSettleTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(120))
                        guard !Task.isCancelled else { return }
                        applySettledMeasurement()
                        measurementSettleTask = nil
                    }
                }
            }
            // Watches for the secret transparency code while the panel is key and toggles the egg. A
            // sibling of `PopoverKeyReader` that only observes (never consumes), so it can't disturb
            // navigation or typing.
            .background(TooMuchTransparencyKeyReader { transparency.toggleSecretCode() })
            // Installed for the provider cards' expand carets: retargets the panel height inside the
            // caret's own `withAnimation`, so rows, panel edge, and footer share one spring clock.
            .onAppear {
                MenuBarPopover.coAnimateExpansion = { providerID, expanding in
                    guard let fromIdeal = panelRetargetBaseline else { return }
                    let (key, estimate) = expansionMetrics(for: providerID)
                    let delta = expansionDeltas[key] ?? estimate
                    // Learn only from a clean toggle: while another morph or debounce is in flight,
                    // `fromIdeal` is an intermediate value and must not be cached.
                    if !expansionSettling, measurementSettleTask == nil {
                        pendingExpansion = (key, fromIdeal, estimate)
                    } else {
                        pendingExpansion = nil
                    }
                    expansionSettling = true
                    let ideal = fromIdeal + (expanding ? delta : -delta)
                    // Plain assignment: this runs inside the caret's `withAnimation(Motion.spring)`, so
                    // the change rides that same transaction. The measurement that follows only issues
                    // a correction when the delta was off (a provider's first-ever toggle).
                    animatedHeight = MenuBarPopover.clampHeight?(ideal) ?? ideal
                    armFallbackSettle()
                }
                MenuBarPopover.coAnimateHeightDelta = { delta in
                    guard let fromIdeal = panelRetargetBaseline else { return }
                    // Nothing to learn here — the caller computes its delta fresh each time — so a
                    // caret toggle's pending learn must not absorb this change's measurement.
                    pendingExpansion = nil
                    expansionSettling = true
                    let ideal = fromIdeal + delta
                    // Plain assignment: rides the caller's `withAnimation(Motion.spring)`.
                    animatedHeight = MenuBarPopover.clampHeight?(ideal) ?? ideal
                    armFallbackSettle()
                }
            }
            // Reaches `modeBody`, the `PopoverSurface` background, the `.tooMuchTransparency` egg layers
            // (applied on the visual panel above), and every card: drives whether surfaces paint their
            // opaque base or clear to the behind-window vibrancy backdrop.
            .environment(\.popoverSurfaceTreatment, transparency.surfaceTreatment)
            // Applied outside `.tooMuchTransparency` so it reaches both that modifier's layers and
            // in-content `partyPulse` views. Sourced from show/hide chokepoints rather than window
            // occlusion, since `.canJoinAllSpaces` panels occlude briefly on Space switches.
            .environment(\.popoverIsVisible, transparency.popoverShown)
            .environment(\.popoverCloseCount, transparency.popoverCloseCount)
    }

    /// Resolves a provider's saved widgets against the live account and hands the deterministic
    /// math to `ExpansionHeightEstimator` (where it is unit-tested): the view only supplies layout
    /// descriptors, live row data, and plan applicability.
    private func revealedExpansionRows(for group: ProviderGroup) -> [ExpansionHeightEstimator.Row] {
        func rows(_ widgets: [PlacedWidget]) -> [ExpansionHeightEstimator.Row] {
            widgets.compactMap { widget in
                guard let descriptor = layout.descriptor(for: widget) else { return nil }
                return ExpansionHeightEstimator.Row(
                    id: descriptor.id,
                    data: dataStore.data(for: descriptor),
                    isApplicable: dataStore.isMetricApplicable(descriptor)
                )
            }
        }
        return ExpansionHeightEstimator.expandedSectionRows(
            alwaysShown: rows(group.alwaysShownWidgets),
            expanded: rows(group.expandedWidgets),
            hasNotice: dataStore.usageUnavailableMessage(
                for: group.provider.id,
                placedDescriptors: (group.alwaysShownWidgets + group.expandedWidgets).compactMap {
                    layout.descriptor(for: $0)
                }
            ) != nil
        )
    }

    /// Resolves both the learned-delta cache key and first-toggle height estimate in a single
    /// `dashboardGroups` + `revealedExpansionRows` pass.
    private func expansionMetrics(for providerID: String) -> (key: String, estimate: CGFloat) {
        guard let group = layout.dashboardGroups(dataStore: dataStore).first(where: { $0.provider.id == providerID }) else {
            return (providerID, 0)
        }
        let revealed = revealedExpansionRows(for: group)
        let links = group.provider.visibleLinks
        let key = ExpansionHeightEstimator.deltaKey(
            providerID: providerID,
            revealedRows: revealed,
            hasLinks: !links.isEmpty
        )
        let estimate = ExpansionHeightEstimator.estimatedDelta(
            revealedRows: revealed,
            linkCount: links.count
        )
        return (key, estimate)
    }

    /// Baseline height for a co-animated panel retarget, or `nil` if unestablished. While an earlier
    /// morph is settling, build on `animatedHeight` (the driven target) rather than the intermediate
    /// `measuredIdeal`; a clean change builds on the settled measurement.
    private var panelRetargetBaseline: CGFloat? {
        guard didEstablishHeight, animatedHeight > 0, layout.screen == .dashboard else { return nil }
        return expansionSettling
            ? animatedHeight
            : (heightCoordinator.measuredIdeal[.dashboard] ?? animatedHeight)
    }

    /// Arms a 600ms fallback settle so a zero-delta or coalesced morph cannot leave
    /// `expansionSettling` stuck `true` when `.onChange(of: measuredIdeal)` never fires.
    private func armFallbackSettle() {
        measurementSettleTask?.cancel()
        measurementSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            applySettledMeasurement()
            measurementSettleTask = nil
        }
    }

    /// Runs once debounced measurements settle: learns a pending caret toggle's exact delta and
    /// issues at most one corrective spring retarget.
    private func applySettledMeasurement() {
        // Must clear before any early-exit guard so later ordinary content changes do not get stuck
        // on the debounce path.
        expansionSettling = false
        guard transparency.popoverShown else { pendingExpansion = nil; return }
        guard layout.screen == .dashboard else { pendingExpansion = nil; return }
        guard let target = heightCoordinator.target(for: layout.screen) else { return }
        // Sanity-check the learned delta against the estimate so unrelated concurrent height
        // changes (e.g. a refresh or banner dismissal) are not cached.
        if let pending = pendingExpansion, let ideal = heightCoordinator.measuredIdeal[.dashboard] {
            let learned = abs(ideal - pending.fromTarget)
            if abs(learned - pending.estimate) <= max(60, pending.estimate * 0.75) {
                expansionDeltas[pending.cacheKey] = learned
            }
            pendingExpansion = nil
        }
        // Mid-slide, the switch completion owns the target height.
        guard !isSliding, abs(target - animatedHeight) > 1 else { return }
        withAnimation(Motion.spring) { animatedHeight = target }
    }

    private func resetTransientState() {
        // Backstop for any popover-close path the status-item controller's hide doesn't cover: clear a
        // tooltip the cursor was resting on, since the closed popover fires no hover-exit. The Usage
        // Trend hover popover rides the same backstop.
        HoverTooltips.dismissAll()
        HoverPopoverState.dismissAll()
        slideTask?.cancel()
        slideTask = nil
        if layout.screen != .dashboard { layout.screen = .dashboard }
        // Reset slide state unconditionally so closing mid-slide back to Dashboard (where
        // `layout.screen` is already `.dashboard`) never leaves `SlideProgressBridge` mid-flight.
        animatedSlideID = layout.screenSlideID
        settledSlideID = layout.screenSlideID
        slideProgress = 1
        SlideProgressBridge.push(1)
        reorderLift = nil
        // Unmount any parked page while hidden so the next open pays no teardown cost.
        pages = []
        layout.clearShareConfirmation()
        layout.clearCustomizationNotice()
        layout.clearPinLimitNotice()
        // Dismiss modals because the SwiftUI tree survives `orderOut`.
        activeModal = nil
        renameDraft = ""
        renameSeed = ""
        measurementSettleTask?.cancel()
        measurementSettleTask = nil
        // Drop unsettled expansion tracking so close-time collapse is never learned as a delta.
        pendingExpansion = nil
        expansionSettling = false
        // Keep `animatedHeight` across close: hidden re-measurement walks it to the collapsed
        // target so reopening avoids a 0 -> target full-tree re-layout.
        dashboardScrollPosition.scrollTo(edge: .top)
    }

    /// Screen pager using pure horizontal offsets rather than `.transition` (opacity transitions
    /// flatten `.quaternary` glass cards into an opaque layer and flash white). The parked outgoing
    /// page stays wrapped in a constant `frozenHeight` frame so per-frame height morphs do not
    /// re-layout it; `.animation(nil, value:)` prevents mount/unmount from inheriting mode animations.
    private var modeBody: some View {
        ZStack(alignment: .top) {
            // Keyed by screen (not positional branches) so role swaps reuse mounted subtrees.
            ForEach(pagerPages) { page in
                screenView(page.screen)
                    // Parked page freezes at `frozenHeight` so height morphs do not re-layout it.
                    .frame(width: Self.popoverWidth, height: page.frozenHeight, alignment: .top)
                    .offset(x: page.frozenHeight == nil ? screenEntranceOffset : screenExitOffset)
                    .allowsHitTesting(page.frozenHeight == nil)
                    // Disable the parked page for keyboard/shortcuts once the exit settles
                    // (`settledSlideID`), avoiding mid-flight control dimming; hide from VoiceOver immediately.
                    .disabled(page.frozenHeight != nil && settledSlideID == layout.screenSlideID)
                    .accessibilityHidden(page.frozenHeight != nil)
            }
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(nil, value: layout.screenSlideID)
    }

    /// What `modeBody` mounts: the atomically-written `pages`, or just the active screen before
    /// the session's first switch (and after the close-time reset).
    private var pagerPages: [PagerPage] {
        pages.isEmpty ? [PagerPage(screen: layout.screen, frozenHeight: nil)] : pages
    }

    /// Whether a parked outgoing page is mounted beside the active one — the full-width push plays
    /// only then (see `screenEntranceOffset`).
    private var hasParkedPage: Bool {
        pages.contains { $0.frozenHeight != nil }
    }

    /// True from the moment `layout.screen` changes until the slide reaches the incoming screen.
    private var isSliding: Bool {
        layout.screenSlideID != 0
            && (layout.screenSlideID != animatedSlideID || slideProgress < 1)
    }

    /// Horizontal offset for the entering page: full panel width when tiling beside a parked page,
    /// or `screenEntranceDistance` otherwise. Stays at start position until `animatedSlideID` catches up.
    private var screenEntranceOffset: CGFloat {
        guard isSliding, !reduceMotion else { return 0 }
        let travel = hasParkedPage ? Self.popoverWidth : Self.screenEntranceDistance
        return slideDirection * travel * (1 - slideRenderProgress)
    }

    /// The outgoing page's travel: the full panel width opposite the entrance, so the two screens
    /// tile edge-to-edge and the switch reads as one connected push.
    private var screenExitOffset: CGFloat {
        -slideDirection * Self.popoverWidth * slideRenderProgress
    }

    /// +1 when the destination sits to the right of the screen being left (it enters from the
    /// trailing edge), -1 on the way back.
    private var slideDirection: CGFloat {
        layout.screenSlideFrom.slideRank < layout.screen.slideRank ? 1 : -1
    }

    /// The slide progress this transition renders at: pinned to zero until the freshly-started
    /// transition's state has committed (see `animatedSlideID`).
    private var slideRenderProgress: CGFloat {
        animatedSlideID == layout.screenSlideID ? slideProgress : 0
    }

    /// Builds one pager page with its own pinned chrome, keyed on `screen` (never `layout.screen`)
    /// so the outgoing page keeps drawing its own bar and footer while sliding out.
    @ViewBuilder
    private func screenView(_ screen: PopoverScreen) -> some View {
        scrollBody(for: screen)
            .softTopScrollEdge()
            .softBottomScrollEdge()
            .pinnedTopBar(spacing: 0) {
                PopoverTopBar(
                    screen: screen,
                    layout: layout,
                    height: Self.topBarHeight,
                    horizontalPadding: Self.footerHorizontalPadding,
                    onRequestResetAll: { presentModal(.resetAllCustomization) }
                )
            }
            .pinnedFooter(spacing: 0) {
                // Safe-area inset (rather than a bottom overlay) keeps the footer locked to the
                // animated frame's bottom edge on every interpolated morph frame without phase lag.
                PopoverFooter(
                    screen: screen,
                    layout: layout,
                    dataStore: dataStore,
                    horizontalPadding: Self.footerHorizontalPadding,
                    height: Self.footerHeight
                )
            }
    }

    /// The scrolling content for the current screen, without chrome.
    @ViewBuilder
    private func scrollBody(for screen: PopoverScreen) -> some View {
        switch screen {
        case .dashboard:
            DashboardContentView(
                container: container,
                layout: layout,
                updater: updater,
                heightCoordinator: heightCoordinator,
                reorderSpaceName: Self.reorderSpace,
                horizontalPadding: Self.outerPadding,
                bottomGap: Self.contentBottomGap,
                reorderLift: $reorderLift,
                scrollPosition: $dashboardScrollPosition,
                onRenameCard: presentRenameModal
            )
        case .customize:
            CustomizeView(
                heightCoordinator: heightCoordinator,
                reorderSpaceName: Self.reorderSpace,
                reorderLift: $reorderLift
            )
        }
    }

    // MARK: - In-panel modals

    private func presentRenameModal(cardID: String) {
        // Pre-fill with the current visible name (custom label if set, otherwise the derived
        // default) so the user can edit the default directly instead of starting blank.
        let initial = container.accounts.resolvedDisplayName(cardID: cardID) ?? ""
        renameSeed = initial
        renameDraft = initial
        presentModal(.renameCard(cardID: cardID))
    }

    private func presentModal(_ modal: PopoverModal) {
        reorderLift = nil
        HoverTooltips.dismissAll()
        HoverPopoverState.dismissAll()
        withAnimation(Motion.snappy) {
            activeModal = modal
        }
    }

    private func dismissModal() {
        withAnimation(Motion.snappy) {
            activeModal = nil
        }
    }

    private func dropInvalidModal() {
        if let modal = activeModal,
           !modal.isValid(on: layout.screen, customizeProviderID: layout.customizeProviderID) {
            activeModal = nil
        }
    }

    private func commitRename(cardID: String) {
        let trimmedDraft = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSeed = renameSeed.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDraft != trimmedSeed {
            // A cleared field (or matching the derived default) resets back to the derived name.
            container.accounts.rename(cardID: cardID, to: renameDraft)
        }
        dismissModal()
    }

    private func confirmResetAll() {
        dismissModal()
        withAnimation(Motion.spring) {
            layout.resetToDefault()
            container.reseedEnabledProviders()
        }
    }

}

/// Non-hit-testing popover backdrop matching `PopoverBackdropView` (`Theme.traySurface` when opaque,
/// clear when translucent so the behind-window vibrancy shows through).
private struct PopoverSurface: View {
    @Environment(\.popoverSurfaceTreatment) private var treatment

    var body: some View {
        Group {
            switch treatment {
            case .opaque:
                Theme.traySurface
            case .translucent:
                // Clear so what's behind the page shows through: the behind-window vibrancy backdrop —
                // the blurred desktop for increased/drunk, and the same desktop tinted by the party
                // gradient for party mode.
                Color.clear
            }
        }
        .allowsHitTesting(false)
    }
}
