import AppKit
import SwiftUI

/// Interactive floating inspect card rendered in a borderless, non-activating `NSPanel` that matches
/// Runway's dashboard surface treatment and sits cleanly above the menu-bar panel without eating
/// clicks elsewhere on the dashboard.
extension View {
    /// Attaches a floating inspect card driven by `state` (`HoverPopoverState`) to this anchor view.
    ///
    /// - `isEnabled`: skips mounting any AppKit anchor when the row currently has no inspect card.
    /// - `updateKey`: lightweight `Equatable` fingerprint of the card's live inputs so parent re-renders
    ///   (such as hover-exit highlight transitions) do not trigger redundant `NSHostingView` swaps.
    func hoverCard<UpdateKey: Equatable, CardContent: View>(
        state: HoverPopoverState,
        isEnabled: Bool = true,
        updateKey: UpdateKey,
        @ViewBuilder content: @escaping () -> CardContent
    ) -> some View {
        modifier(HoverCardModifier(
            state: state,
            isEnabled: isEnabled,
            updateKey: updateKey,
            cardContent: content
        ))
    }
}

/// Distinct panel subclass so `PanelOutsideClickPolicy` recognizes clicks inside an interactive
/// floating inspect card and keeps both the dashboard panel and the inspect card open.
final class HoverCardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct HoverCardModifier<UpdateKey: Equatable, CardContent: View>: ViewModifier {
    let state: HoverPopoverState
    let isEnabled: Bool
    let updateKey: UpdateKey
    let cardContent: () -> CardContent

    @Environment(\.hoverTooltipsDisabled) private var disabled
    @Environment(\.popoverSurfaceTreatment) private var treatment
    @State private var id = UUID()
    @State private var anchor = TooltipAnchor()

    private struct SyncToken: Equatable {
        let presentationID: UUID
        let treatment: PopoverSurfaceTreatment
        let updateKey: UpdateKey
    }

    func body(content view: Content) -> some View {
        // Keep one structural view tree regardless of `isEnabled` / `disabled` so toggling hover
        // eligibility inside an animated transaction (such as expanding a card with an expiring
        // reset dot) never destroys and recreates `view` mid-spring. Short-circuit `@Observable`
        // state reads behind `active` so inactive rows never subscribe to hover state churn.
        let active = !disabled && isEnabled
        let shouldPresent = active && state.isPresented
        // Mount the invisible AppKit anchor only while active and hovered/open so idle dashboard
        // rows (and off-screen share-card renders where `disabled == true`) carry zero extra
        // `NSViewRepresentable` views.
        let needsAnchor = active && (state.overInline || state.isPresented)
        let syncToken: SyncToken? = active
            ? SyncToken(
                presentationID: state.presentationID,
                treatment: treatment,
                updateKey: updateKey
            )
            : nil
        view
            .background {
                if needsAnchor {
                    TooltipAnchorView(anchor: anchor, onAttach: syncIfPresented)
                }
            }
            .onChange(of: active) { _, isActive in
                if !isActive {
                    state.dismiss()
                    HoverCardPresenter.shared.dismiss(id: id)
                }
            }
            .onChange(of: shouldPresent) { _, presented in
                if presented {
                    presentCurrent()
                } else {
                    HoverCardPresenter.shared.dismiss(id: id)
                }
            }
            // Only push live content updates into the open floating card when the card's actual
            // inputs or surface treatment change — never on unrelated parent hover/tick re-renders.
            .onChange(of: syncToken) { _, token in
                if token != nil {
                    syncIfPresented()
                }
            }
            .onDisappear {
                HoverCardPresenter.shared.dismiss(id: id)
            }
    }

    private func syncIfPresented() {
        guard state.isPresented else { return }
        presentCurrent()
    }

    private func presentCurrent() {
        HoverCardPresenter.shared.present(
            id: id,
            presentationID: state.presentationID,
            anchor: anchor,
            treatment: treatment,
            isPinned: { [weak state] in state?.isPinned ?? false },
            onHoverChange: { [weak state] inside in state?.detailHover(inside) },
            onForceDismiss: { [weak state] in state?.dismiss() },
            content: AnyView(cardContent())
        )
    }
}

/// Owns the single reused interactive floating inspect card panel. Only one inspect card can be on
/// screen at a time; a pinned card (mid-confirm / mid-claim) refuses takeover until unpinned.
@MainActor
final class HoverCardPresenter {
    static let shared = HoverCardPresenter()

    enum Placement {
        case above
        case below
    }

    private final class TrackingHostView: NSHostingView<AnyView> {
        var onHoverChange: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            onHoverChange?(true)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            onHoverChange?(false)
        }
    }

    private(set) var shownID: UUID?
    private var shownPresentationID: UUID?
    private weak var shownAnchor: TooltipAnchor?
    private var shownAnchorRect: NSRect?
    private var shownPlacement: Placement = .above
    private var shownIsPinned: (() -> Bool)?
    private var shownOnForceDismiss: (() -> Void)?
    private var scrollObserver: NSObjectProtocol?

    private let host = TrackingHostView(rootView: AnyView(EmptyView()))
    private let panel = HoverCardPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )

    init() {
        panel.isFloatingPanel = true
        // Above the main `.popUpMenu` dashboard panel, and one level below `TooltipPresenter`
        // (`.popUpMenu + 2`) so micro-tooltips inside an inspect card float cleanly above it.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.animationBehavior = .none
        // The presenter sets the frame. Keep fittingSize without changing window limits during layout.
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
    }

    var isPanelVisible: Bool { panel.isVisible }

    func present(
        id: UUID,
        presentationID: UUID,
        anchor: TooltipAnchor,
        treatment: PopoverSurfaceTreatment,
        isPinned: @escaping () -> Bool,
        onHoverChange: @escaping (Bool) -> Void,
        onForceDismiss: @escaping () -> Void,
        content: AnyView
    ) {
        // Never let another hover target tear down a pinned multi-step flow (e.g. Codex reset claim).
        if let previousID = shownID, previousID != id, shownIsPinned?() == true {
            onForceDismiss()
            return
        }

        guard let anchorRect = anchor.screenRect else {
            if shownID == id {
                hidePanel()
            }
            onForceDismiss()
            return
        }

        let isNewPresentation = shownID != id || shownPresentationID != presentationID || !panel.isVisible
        if let previousID = shownID, previousID != id {
            let previousDismiss = shownOnForceDismiss
            clearStateOnly()
            previousDismiss?()
        }

        if isNewPresentation {
            // Clear any background tooltip (e.g. a tile card) before revealing an interactive card.
            TooltipPresenter.shared.dismissAll()
        }

        shownID = id
        shownPresentationID = presentationID
        shownAnchor = anchor
        shownAnchorRect = anchorRect
        shownIsPinned = isPinned
        shownOnForceDismiss = onForceDismiss
        host.onHoverChange = onHoverChange

        if let hostAppearance = anchor.view?.window?.effectiveAppearance {
            panel.appearance = hostAppearance
        }

        let wrapped = HoverCardSurface { content }
            .environment(\.popoverSurfaceTreatment, treatment)
            .id(presentationID)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] newSize in
                self?.contentSizeDidChange(newSize, for: presentationID)
            }

        host.rootView = AnyView(wrapped)
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize

        // If the content collapsed to zero size, tear down cleanly instead of leaving an invisible
        // mouse-intercepting panel on screen.
        guard size.width > 0, size.height > 0 else {
            hidePanel()
            onForceDismiss()
            return
        }

        if isNewPresentation {
            let positioned = Self.frame(for: size, anchor: anchorRect, preferredPlacement: nil)
            shownPlacement = positioned.placement
            panel.setFrame(positioned.frame, display: true)
            panel.invalidateShadow()
            observeScroll(for: anchor)

            if Motion.reduceMotionEnabled {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            } else {
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.12
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        } else {
            let positioned = Self.frame(for: size, anchor: anchorRect, preferredPlacement: shownPlacement)
            if frameNeedsUpdate(positioned.frame) {
                panel.setFrame(positioned.frame, display: true)
                panel.invalidateShadow()
            }
        }
    }

    func dismiss(id: UUID) {
        guard shownID == id else { return }
        hidePanel()
    }

    /// Dismisses the open inspect card only when it is not pinned in a multi-step flow (such as a
    /// Codex reset confirmation). Called when a read-only tile card opens elsewhere.
    func dismissUnpinned() {
        guard shownID != nil, !(shownIsPinned?() ?? false) else { return }
        let dismissCallback = shownOnForceDismiss
        hidePanel()
        dismissCallback?()
    }

    /// Tears down any visible inspect card immediately (popover close, navigation, drag start).
    func dismissAll() {
        hidePanel()
    }

    private func contentSizeDidChange(_ newSize: CGSize, for presentationID: UUID) {
        guard shownPresentationID == presentationID, panel.isVisible,
              newSize.width > 0, newSize.height > 0
        else { return }
        let anchorRect = shownAnchor?.screenRect ?? shownAnchorRect
        guard let anchorRect else { return }
        shownAnchorRect = anchorRect
        let positioned = Self.frame(for: newSize, anchor: anchorRect, preferredPlacement: shownPlacement)
        guard frameNeedsUpdate(positioned.frame) else { return }
        panel.setFrame(positioned.frame, display: true)
        panel.invalidateShadow()
    }

    /// Attaches one scoped scroll observer on the anchor's enclosing clip view only while the card is
    /// visible: unpinned cards dismiss on scroll; pinned cards follow their scrolled anchor.
    private func observeScroll(for anchor: TooltipAnchor) {
        removeScrollObserver()
        guard let clipView = anchor.view?.enclosingScrollView?.contentView else { return }
        clipView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleAnchorScroll()
            }
        }
    }

    private func handleAnchorScroll() {
        guard shownID != nil, panel.isVisible else { return }
        if shownIsPinned?() == true {
            guard let anchorRect = shownAnchor?.screenRect else {
                let dismissCallback = shownOnForceDismiss
                hidePanel()
                dismissCallback?()
                return
            }
            shownAnchorRect = anchorRect
            let positioned = Self.frame(for: panel.frame.size, anchor: anchorRect, preferredPlacement: shownPlacement)
            if frameNeedsUpdate(positioned.frame) {
                panel.setFrame(positioned.frame, display: true)
            }
        } else {
            let dismissCallback = shownOnForceDismiss
            hidePanel()
            dismissCallback?()
        }
    }

    private func removeScrollObserver() {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
    }

    private func frameNeedsUpdate(_ target: NSRect) -> Bool {
        abs(panel.frame.minX - target.minX) > 0.5
            || abs(panel.frame.minY - target.minY) > 0.5
            || abs(panel.frame.width - target.width) > 0.5
            || abs(panel.frame.height - target.height) > 0.5
    }

    private func clearStateOnly() {
        removeScrollObserver()
        shownID = nil
        shownPresentationID = nil
        shownAnchor = nil
        shownAnchorRect = nil
        shownIsPinned = nil
        shownOnForceDismiss = nil
        host.onHoverChange = nil
    }

    private func hidePanel() {
        clearStateOnly()
        if panel.isVisible {
            panel.orderOut(nil)
        }
        panel.alphaValue = 1
        host.rootView = AnyView(EmptyView())
    }

    /// Computes screen-clamped placement above (or below if clipped) `anchor`. When `preferredPlacement`
    /// is set (during live in-place resizes or pinned scroll tracking), keeps the same side so the card
    /// never flips mid-interaction.
    static func frame(
        for size: CGSize,
        anchor: NSRect,
        preferredPlacement: Placement?,
        visibleFrame: NSRect? = nil
    ) -> (frame: NSRect, placement: Placement) {
        let gap = HoverDetailMetrics.anchorGap
        let screenVisible: NSRect? = visibleFrame ?? (
            NSScreen.screens.first { $0.frame.intersects(anchor) || $0.frame.contains(anchor.origin) }
                ?? NSScreen.main
        )?.visibleFrame

        var x = anchor.midX - size.width / 2
        let placement: Placement
        if let preferredPlacement {
            placement = preferredPlacement
        } else if let visible = screenVisible, anchor.maxY + gap + size.height > visible.maxY {
            placement = .below
        } else {
            placement = .above
        }

        var y = placement == .above
            ? anchor.maxY + gap
            : anchor.minY - gap - size.height

        if let visible = screenVisible {
            x = max(visible.minX, min(x, visible.maxX - size.width))
            y = max(visible.minY, min(y, visible.maxY - size.height))
        }
        return (NSRect(origin: NSPoint(x: x.rounded(), y: y.rounded()), size: size), placement)
    }
}
