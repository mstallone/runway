import SwiftUI
import AppKit

/// Handles the popover's two bare navigation keys via a local key monitor. SwiftUI
/// `.keyboardShortcut` is unreliable here — a hidden/zero-size shortcut button never registers, and
/// even a visible default button only fires when the popover is the key window — so the popover's
/// keyboard navigation rides this low-level monitor instead, which sees the raw keyDown the moment
/// the app processes it.
///
/// - **Esc**: `onEscape` gets first refusal (e.g. backing out of Customize); when it declines, the
///   popover is dismissed through `MenuBarPopover.dismiss`, the same path a status-item click takes
///   — so it stays in sync, reopens in one click, and trips the controller's visibility reset
///   (cancelling edit mode + the jiggle).
/// - **Return**: `onReturn` navigates into or back out of Customize (the same affordance the footer's
///   gear options menu's Customize item carries). Consuming the key here is also what stops a bare
///   Return from falling through and dismissing the popover.
struct PopoverKeyReader: NSViewRepresentable {
    /// Called on Esc BEFORE the `NSText` focus guard so an in-panel modal (like Rename Card, whose
    /// text field is first responder) still cancels cleanly on Esc. Skipped while an IME has active
    /// marked text so composition can cancel first. Return `true` when a modal consumed Esc.
    var onModalEscape: @MainActor () -> Bool = { false }
    /// Called first on Esc. Return `true` when the press was handled in-popover (Esc then does
    /// NOT close); return `false` to let the popover dismiss.
    var onEscape: @MainActor () -> Bool = { false }
    /// Called on plain (unmodified) Return. Return `true` to consume it (e.g. toggling Customize);
    /// `false` lets the key fall through to a focused control.
    var onReturn: @MainActor () -> Bool = { false }
    /// Called on ⌘, (opens the standalone Settings window). Handled on this always-on monitor — the
    /// same one as Esc/Return — so it works from every screen. The gear options menu's Settings item
    /// carries ⌘, only as a *label*: while that menu is open the item handles it, while it's closed
    /// this monitor does, so they never both fire.
    var onSettings: @MainActor () -> Bool = { false }
    /// Called on ⌘M (opens the standalone Memory window). Same arrangement as `onSettings`: this
    /// always-on monitor handles it from every screen, and the gear options menu's Memory item
    /// carries ⌘M only as a label, so the two can never both fire.
    var onMemory: @MainActor () -> Bool = { false }
    /// Called on plain ⌘Z (undo). Rides this monitor — same reasons as Esc/Return: a hidden SwiftUI
    /// shortcut only fires when the popover is the key window, which the panel isn't always for. By the
    /// time this runs the monitor has already confirmed the panel owns the keystroke and no text field is
    /// editing (those keep their own ⌘Z), so callers should return `true` and consume it whether or not an
    /// undo happened — returning `false` only lets AppKit beep on an empty undo.
    var onUndo: @MainActor () -> Bool = { false }

    func makeNSView(context: Context) -> NSView {
        let view = MonitorView()
        view.onModalEscape = onModalEscape
        view.onEscape = onEscape
        view.onReturn = onReturn
        view.onSettings = onSettings
        view.onMemory = onMemory
        view.onUndo = onUndo
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? MonitorView else { return }
        view.onModalEscape = onModalEscape
        view.onEscape = onEscape
        view.onReturn = onReturn
        view.onSettings = onSettings
        view.onMemory = onMemory
        view.onUndo = onUndo
    }

    /// Whether a bare-key keyDown belongs to the popover: its key window must *be* the panel. The
    /// panel is a non-activating key window that takes focus the instant it opens, so a foreign key
    /// window (an open About panel, a tracking `NSMenu` from the gear options menu or a Settings picker) — or
    /// no key window at all — is correctly *not* the popover's, and Esc/Return leave it alone instead
    /// of hijacking it. (An earlier build also claimed a nil key window, to paper over `NSPopover`'s
    /// activation race; the `NSPanel` removed that race, so the strict match is correct and safer.)
    // `nonisolated`: a pure comparison of two Sendable `ObjectIdentifier`s. The enclosing struct is
    // implicitly @MainActor (it stores @MainActor closures), which would otherwise wall this helper off
    // from non-MainActor callers — including its own tests (3 verified [#ActorIsolatedCall] warnings).
    nonisolated static func keyTargetsPopover(eventWindowID: ObjectIdentifier?, popoverWindowID: ObjectIdentifier) -> Bool {
        eventWindowID == popoverWindowID
    }

    /// Whether an in-panel modal should get first refusal on a keyDown before the `NSText` guard
    /// hands editing keys to the field editor: only Esc, and never while an IME has marked text
    /// (so Esc cancels active composition before cancelling the modal).
    nonisolated static func shouldInterceptModalEscape(action: Action, hasMarkedText: Bool) -> Bool {
        action == .escape && !hasMarkedText
    }

    enum Action: Equatable {
        case escape, `return`, settings, memory, undo

        /// Esc and Return sit on the same key in every layout, so they match by key code.
        /// ⌘,, ⌘M, and ⌘Z match the character typed with ⌘ held, so they follow QWERTZ, AZERTY,
        /// Dvorak, and Dvorak – QWERTY ⌘ layouts.
        init?(_ event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch (event.keyCode, modifiers, event.characters?.lowercased()) {
            case (53, _, _): self = .escape
            case (36, [], _): self = .return
            case (_, [.command], ","): self = .settings
            case (_, [.command], "m"): self = .memory
            case (_, [.command], "z"): self = .undo
            default: return nil
            }
        }
    }

    final class MonitorView: NSView {
        var onModalEscape: (@MainActor () -> Bool)?
        var onEscape: (@MainActor () -> Bool)?
        var onReturn: (@MainActor () -> Bool)?
        var onSettings: (@MainActor () -> Bool)?
        var onMemory: (@MainActor () -> Bool)?
        var onUndo: (@MainActor () -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let action = Action(event) else { return event }
                let eventWindowID = event.window.map(ObjectIdentifier.init)
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    // Only act while the popover is on-screen; the SwiftUI tree (and this monitor) can
                    // outlive a close, and `isVisible` stands in for `NSPopover.isShown`.
                    guard let self, let window = self.window, window.isVisible else { return false }
                    // The key must target the popover — its key window must be the panel, so a key
                    // pressed while a menu / About panel owns focus is left alone (see `keyTargetsPopover`).
                    // This is also what hands ⌘, to an open options menu's own item instead of here.
                    guard PopoverKeyReader.keyTargetsPopover(
                        eventWindowID: eventWindowID,
                        popoverWindowID: ObjectIdentifier(window)
                    ) else { return false }
                    // Let an active in-panel modal (e.g. Rename Card) cancel on Esc even while its
                    // text field holds focus, unless an IME is actively composing marked text.
                    let hasMarkedText = (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
                    if PopoverKeyReader.shouldInterceptModalEscape(action: action, hasMarkedText: hasMarkedText),
                       self.onModalEscape?() == true {
                        return true
                    }
                    // A text control is editing, or the Settings shortcut recorder is capturing a
                    // combo: the key belongs to it (insert / cancel / record), not to popover nav.
                    if window.firstResponder is NSText || ShortcutRecorderField.isRecordingActive {
                        return false
                    }
                    switch action {
                    case .settings:
                        return self.onSettings?() ?? false
                    case .memory:
                        return self.onMemory?() ?? false
                    case .undo:
                        return self.onUndo?() ?? false
                    case .return:
                        return self.onReturn?() ?? false
                    case .escape:
                        if self.onEscape?() == true {
                            return true
                        }
                        MenuBarPopover.dismiss(fallback: window)
                        return true
                    }
                }
                return consumed ? nil : event
            }
        }
    }
}

/// Lets views inside the popover close it without knowing who owns it.
@MainActor
enum MenuBarPopover {
    /// Installed by `StatusItemController` at launch; closes the popover through the same code
    /// path as a status-item click.
    static var dismissHandler: (() -> Void)?

    /// Installed by `StatusItemController` at launch; opens the popover (e.g. when the user taps a
    /// quota pace notification banner).
    static var showHandler: (() -> Void)?

    /// Auto-fit bridge — the "single clock". SwiftUI owns the animated visual height (the window is a
    /// fixed-size transparent canvas and never resizes while open): a SwiftUI `Animatable` modifier
    /// pushes each interpolated height through `PanelHeightBridge`, which invokes `applyHeight`
    /// synchronously on the main thread so the AppKit backdrop and shadow commit in the same
    /// transaction as the SwiftUI frame they match (see `PanelHeightBridge`). `clampHeight` lets
    /// SwiftUI clamp its target to the same [min, screen-max] range the panel will actually sit at,
    /// so the spring settles exactly on-frame.
    static var applyHeight: ((CGFloat) -> Void)?
    static var clampHeight: ((CGFloat) -> CGFloat)?
    /// Installed by `PanelHeightController`: the visual height the panel opened at (the remembered
    /// per-screen guess). `DashboardView` renders the panel at this height until the first content
    /// measurement establishes the real one — the window itself is a fixed-size transparent canvas
    /// (see `PanelHeightController`), so without this the pre-measurement panel would fill it whole.
    static var openingHeight: (() -> CGFloat)?

    /// Installed by `DashboardView`: retargets the panel height for a provider card's expand/collapse
    /// caret. Call it INSIDE the same `withAnimation` as the `setProviderExpanded` change — the whole
    /// point is that rows, panel edge, and footer then ride one spring clock. Waiting for the content
    /// measurement instead starts a second spring ~2 frames later, which makes SwiftUI sample the
    /// overlapping animations off-vsync and the footer visibly jitters behind the unfolding rows.
    static var coAnimateExpansion: ((_ providerID: String, _ expanding: Bool) -> Void)?

    /// The same single-clock retarget for dashboard content that knows its own height change — the
    /// Total Spend card opening a provider's accounts, switching period, or collapsing to its
    /// headline. Call inside the `withAnimation` that changes the content, with the expected
    /// change in points (positive grows). The settled measurement corrects any estimate error.
    static var coAnimateHeightDelta: ((_ delta: CGFloat) -> Void)?

    /// Closes the popover. Falls back to ordering the given window out if no owner has installed
    /// a handler (which would be a wiring bug, so it's logged loudly by the caller's absence of
    /// effect rather than silently swallowed here).
    static func dismiss(fallback window: NSWindow?) {
        if let dismissHandler {
            dismissHandler()
        } else {
            window?.orderOut(nil)
        }
    }

    static func show() {
        showHandler?()
    }
}
