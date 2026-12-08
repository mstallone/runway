import AppKit

/// Owns the local and global mouse monitors that dismiss the menu-bar panel.
@MainActor
final class PanelOutsideClickMonitor {
    private let panel: MenuBarPanel
    private let statusItem: NSStatusItem
    private let isMorphing: () -> Bool
    /// The panel's current *visual* height. The window is a fixed-size transparent canvas taller than
    /// the visible panel (see `PanelHeightController`), so inside/outside must be judged against the
    /// visual rect — a click in the window's transparent remainder is an outside click.
    private let visualHeight: () -> CGFloat
    private let onInsidePanelClick: () -> Void
    private let onDismiss: () -> Void
    private var monitors: [Any] = []
    /// Monotonic token incremented on every `start()`/`stop()` so a global-click `Task` queued
    /// before a close or reopen cannot dismiss the next open session.
    private(set) var sessionID: UInt64 = 0

    init(
        panel: MenuBarPanel,
        statusItem: NSStatusItem,
        isMorphing: @escaping () -> Bool,
        visualHeight: @escaping () -> CGFloat,
        onInsidePanelClick: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.panel = panel
        self.statusItem = statusItem
        self.isMorphing = isMorphing
        self.visualHeight = visualHeight
        self.onInsidePanelClick = onInsidePanelClick
        self.onDismiss = onDismiss
    }

    func start() {
        stop()
        let expectedSession = sessionID
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            // NSEvent is not Sendable, so only copy these small values before returning to the main actor.
            let windowID = event.window.map(ObjectIdentifier.init)
            let windowTypeName = event.window.map { String(describing: type(of: $0)) }
            MainActor.assumeIsolated {
                self?.handleClick(
                    sessionID: expectedSession,
                    windowID: windowID,
                    windowTypeName: windowTypeName,
                    screenPoint: NSEvent.mouseLocation
                )
            }
            return event
        }) {
            monitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            // Read the location now; the pointer may move before the main-actor task runs.
            let screenPoint = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleClick(
                    sessionID: expectedSession,
                    windowID: nil,
                    windowTypeName: nil,
                    screenPoint: screenPoint
                )
            }
        }) {
            monitors.append(global)
        }
    }

    func stop() {
        sessionID &+= 1
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors = []
    }

    func handleClick(
        sessionID expectedSession: UInt64,
        windowID: ObjectIdentifier?,
        windowTypeName: String?,
        screenPoint: NSPoint
    ) {
        guard !monitors.isEmpty, sessionID == expectedSession else { return }
        let isInsidePanel = PanelOutsideClickPolicy.visualPanelRect(
            panelFrame: panel.frame,
            visualHeight: visualHeight()
        ).contains(screenPoint)
        let hasWindowContext = windowID != nil && windowTypeName != nil
        let buttonWindowID = statusItem.button?.window.map(ObjectIdentifier.init)
        let context = PanelOutsideClickContext(
            isMorphing: isMorphing(),
            hasAttachedSheet: panel.attachedSheet != nil,
            isOnStatusButton: isOnStatusButton(screenPoint),
            isInsidePanel: isInsidePanel,
            // An event routed to the panel window only keeps it open when it also lands on the visible
            // panel — the window extends transparently below it, and a click there must dismiss.
            isPanelWindow: hasWindowContext && windowID == ObjectIdentifier(panel) && isInsidePanel,
            isStatusItemWindow: hasWindowContext && windowID == buttonWindowID,
            eventWindowTypeName: hasWindowContext ? windowTypeName : nil
        )

        if PanelOutsideClickPolicy.shouldKeepOpen(context) {
            // Don't fire `onInsidePanelClick` when the click landed inside a floating child window
            // (such as an interactive `HoverCardPanel` overlapping the dashboard frame), otherwise
            // `onInsidePanelClick` would dismiss the card before its button's mouse-up fires.
            if isInsidePanel, !PanelOutsideClickPolicy.isFloatingChildWindow(context) {
                onInsidePanelClick()
            }
            return
        }
        onDismiss()
    }

    private func isOnStatusButton(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem.button, let buttonWindow = button.window else { return false }
        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        return PanelOutsideClickPolicy.pointHitsStatusButton(
            screenPoint,
            buttonFrame: buttonFrame,
            screenTop: buttonWindow.screen?.frame.maxY
        )
    }
}

struct PanelOutsideClickContext {
    var isMorphing = false
    var hasAttachedSheet = false
    var isOnStatusButton = false
    var isInsidePanel = false
    var isPanelWindow = false
    var isStatusItemWindow = false
    var eventWindowTypeName: String?
}

enum PanelOutsideClickPolicy {
    /// The on-screen rect of the *visible* panel: the top `visualHeight` points of the window frame.
    /// The window itself stays at the screen-clamped maximum height while open, so the frame's lower
    /// remainder is transparent dead space that must count as "outside" for dismissal.
    static func visualPanelRect(panelFrame: NSRect, visualHeight: CGFloat) -> NSRect {
        NSRect(
            x: panelFrame.minX,
            y: panelFrame.maxY - min(visualHeight, panelFrame.height),
            width: panelFrame.width,
            height: min(visualHeight, panelFrame.height)
        )
    }

    static func isFloatingChildWindow(_ context: PanelOutsideClickContext) -> Bool {
        guard let name = context.eventWindowTypeName else { return false }
        return name.localizedCaseInsensitiveContains("popover")
            || name.localizedCaseInsensitiveContains("HoverCardPanel")
    }

    static func shouldKeepOpen(_ context: PanelOutsideClickContext) -> Bool {
        context.isMorphing
            || context.hasAttachedSheet
            || context.isOnStatusButton
            || context.isInsidePanel
            || context.isPanelWindow
            || context.isStatusItemWindow
            || context.eventWindowTypeName?.localizedCaseInsensitiveContains("menu") == true
            // A floating hover inspect card (`HoverCardPanel`) or system popover (`_NSPopoverWindow`)
            // is its own window that can extend outside the panel frame, so clicking a control inside
            // it — e.g. the resets "Use" button — must keep the menu-bar panel open.
            || isFloatingChildWindow(context)
    }

    /// Status-button hit test matching macOS menu-bar click routing so outside-click dismissal never
    /// races the button's toggle. Extends the top edge to `screenTop` (macOS routes clicks in the
    /// gap above the button frame to the button) and uses inclusive max edges because a cursor pinned
    /// to the top of the screen reports `screen.maxY`.
    static func pointHitsStatusButton(_ point: NSPoint, buttonFrame: NSRect, screenTop: CGFloat?) -> Bool {
        guard !buttonFrame.isEmpty else { return false }
        let top = max(buttonFrame.maxY, screenTop ?? buttonFrame.maxY)
        return point.x >= buttonFrame.minX && point.x <= buttonFrame.maxX
            && point.y >= buttonFrame.minY && point.y <= top
    }
}
