import SwiftUI
import AppKit

/// Local `keyDown` monitor for popover navigation (Esc, Return, ⌘,, ⌘M, ⌘Q, ⌘Z), used instead of
/// SwiftUI `.keyboardShortcut` so shortcuts work reliably in the non-activating panel.
struct PopoverKeyReader: NSViewRepresentable {
    /// Called on Esc before the `NSText` focus guard so in-panel modals cancel even while a text
    /// field is focused (skipped during active IME composition). Return `true` if handled.
    var onModalEscape: @MainActor () -> Bool = { false }
    /// Called first on Esc; return `true` to handle in-popover, or `false` to dismiss the popover.
    var onEscape: @MainActor () -> Bool = { false }
    /// Called on unmodified Return; return `true` to consume it, or `false` to pass to a control.
    var onReturn: @MainActor () -> Bool = { false }
    /// Called on ⌘, to open Settings (the gear menu item handles ⌘, while open; this handles it closed).
    var onSettings: @MainActor () -> Bool = { false }
    /// Called on ⌘M to open Memory Explorer (mirrors `onSettings`).
    var onMemory: @MainActor () -> Bool = { false }
    /// Called on ⌘Q to quit Runway (mirrors `onSettings` while the lazy gear menu is closed).
    var onQuit: @MainActor () -> Bool = { false }
    /// Called on plain ⌘Z when no text field is editing; return `true` to avoid an AppKit beep.
    var onUndo: @MainActor () -> Bool = { false }

    func makeNSView(context: Context) -> NSView {
        let view = MonitorView()
        view.onModalEscape = onModalEscape
        view.onEscape = onEscape
        view.onReturn = onReturn
        view.onSettings = onSettings
        view.onMemory = onMemory
        view.onQuit = onQuit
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
        view.onQuit = onQuit
        view.onUndo = onUndo
    }

    /// Returns `true` only when the event's key window matches the panel itself, leaving menus,
    /// modals, and other windows untouched.
    /// `nonisolated` so non-MainActor callers (and unit tests) can call this pure `ObjectIdentifier`
    /// comparison without hopping to the main actor.
    nonisolated static func keyTargetsPopover(eventWindowID: ObjectIdentifier?, popoverWindowID: ObjectIdentifier) -> Bool {
        eventWindowID == popoverWindowID
    }

    /// Whether an in-panel modal should get first refusal on a keyDown before the `NSText` guard
    /// hands editing keys to the field editor: only Esc, and never while an IME has marked text
    /// (so Esc cancels active composition before cancelling the modal).
    nonisolated static func shouldInterceptModalEscape(action: Action, hasMarkedText: Bool) -> Bool {
        action == .escape && !hasMarkedText
    }

    /// Whether a command shortcut should fire even while an `NSText` field inside the popover holds
    /// focus: `⌘Q` quits the app unless the shortcut recorder is actively capturing a combo.
    nonisolated static func shouldBypassTextFocus(action: Action, isRecordingShortcut: Bool) -> Bool {
        action == .quit && !isRecordingShortcut
    }

    enum Action: Equatable {
        case escape, `return`, settings, memory, quit, undo

        /// Esc and Return sit on the same key in every layout, so they match by key code.
        /// ⌘,, ⌘M, ⌘Q, and ⌘Z match the character typed with ⌘ held, so they follow QWERTZ,
        /// AZERTY, Dvorak, and Dvorak – QWERTY ⌘ layouts.
        init?(_ event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch (event.keyCode, modifiers, event.characters?.lowercased()) {
            case (53, _, _): self = .escape
            case (36, [], _): self = .return
            case (_, [.command], ","): self = .settings
            case (_, [.command], "m"): self = .memory
            case (_, [.command], "q"): self = .quit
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
        var onQuit: (@MainActor () -> Bool)?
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
                    // ⌘Q quits even while a popover text field (e.g. Rename Card) holds focus,
                    // matching the former SwiftUI Menu `.keyboardShortcut("q")` behavior.
                    if PopoverKeyReader.shouldBypassTextFocus(
                        action: action,
                        isRecordingShortcut: ShortcutRecorderField.isRecordingActive
                    ) {
                        return self.onQuit?() ?? false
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
                    case .quit:
                        return self.onQuit?() ?? false
                    case .undo:
                        return self.onUndo?() ?? false
                    case .return:
                        return self.onReturn?() ?? false
                    case .escape:
                        if HoverCardPresenter.shared.isPanelVisible {
                            HoverPopoverState.dismissAll()
                            return true
                        }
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

    /// Single-clock height bridge: SwiftUI drives interpolated height updates through `applyHeight`
    /// on the main thread so the AppKit backdrop and shadow commit on the same frame; `clampHeight`
    /// aligns SwiftUI's target with the panel's `[min, screenMax]` bounds.
    static var applyHeight: ((CGFloat) -> Void)?
    static var clampHeight: ((CGFloat) -> CGFloat)?
    /// Remembered per-screen opening height used until the first content measurement completes.
    static var openingHeight: (() -> CGFloat)?

    /// Retargets panel height for a provider expand/collapse toggle; call inside the same
    /// `withAnimation` block as `setProviderExpanded` so rows, edge, and footer share one spring.
    static var coAnimateExpansion: ((_ providerID: String, _ expanding: Bool) -> Void)?

    /// Retargets panel height for content with a known point delta (positive grows); call inside
    /// the same `withAnimation` block as the state change.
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
