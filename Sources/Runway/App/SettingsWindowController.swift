import AppKit
import SwiftUI

/// Lets callers anywhere in the app — the popover footer's gear menu, the Customize cross-link, the
/// ⌘, key monitor, the status item's context menu, and the app menu's Settings… item (in the
/// RunwayApp target, hence `public`) — open the standalone Settings window without knowing who owns
/// it. Installed by `StatusItemController` at launch, mirroring the `MenuBarPopover` handler pattern.
@MainActor
public enum SettingsWindowLink {
    /// Closes the popover (when open) and shows the Settings window.
    static var openHandler: (() -> Void)?

    public static func open() {
        openHandler?()
    }
}

/// The Settings window: a plain titled window that also closes on Esc, ⌘W, and ⌘Q. As a menu-bar
/// accessory app Runway has no visible main menu to route ⌘W through, so the window handles the
/// keystroke itself when it bubbles up the responder chain unclaimed.
final class SettingsWindow: NSWindow {
    /// While this window is up the app is promoted to `.regular`, so the app menu's Quit item
    /// (⌘Q) is live and would take down the whole menu-bar app. Key equivalents are offered to
    /// the key window before the main menu, so claim ⌘Q here and close just this window — quitting
    /// Runway stays on the popover's power button (⌘Q there) and the status item's context menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        if modifiers == .command,
           let key = event.charactersIgnoringModifiers?.lowercased(),
           key == "q" || key == "w",
           !ShortcutRecorderField.isRecordingActive {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // Esc belongs to the shortcut recorder while it's capturing a combo (cancel), and to a live
        // text field (end editing) — same carve-outs as the popover's key monitor.
        if event.keyCode == 53, // Esc
           !ShortcutRecorderField.isRecordingActive,
           !(firstResponder is NSText) {
            close()
            return
        }
        super.keyDown(with: event)
    }
}

/// Owns the standalone Settings window.
///
/// Built lazily on first open, mounts only the selected toolbar pane's SwiftUI tree, and tears down
/// the window and hosting controller on `windowWillClose` so a closed window uses no CPU or memory.
/// Per-pane content heights and the window's top-left corner persist across sessions.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private let paneBuilder: @MainActor (SettingsPane, @escaping @MainActor (CGFloat) -> Void) -> AnyView
    private let defaults: UserDefaults
    private let activation: ActivationPolicyCoordinator

    private var window: SettingsWindow?
    private var hosting: NSHostingController<AnyView>?
    var currentWindow: NSWindow? { window }
    private var selectedPane: SettingsPane

    private static let paneKey = "runway.settings.pane"
    private static let topLeftXKey = "runway.settings.topLeftX"
    private static let topLeftYKey = "runway.settings.topLeftY"
    /// Opening guess for a pane that has never reported its content height.
    private static let defaultContentHeight: CGFloat = 440
    private static let minimumContentHeight: CGFloat = 140

    convenience init(
        container: AppContainer,
        updater: UpdaterController,
        defaults: UserDefaults = .standard,
        activation: ActivationPolicyCoordinator = .shared
    ) {
        self.init(defaults: defaults, activation: activation) { pane, onHeight in
            AnyView(
                SettingsPaneHost(pane: pane, onContentHeightChange: onHeight)
                    .environment(container)
                    .environment(updater)
            )
        }
    }

    init(
        defaults: UserDefaults = .standard,
        activation: ActivationPolicyCoordinator = .shared,
        paneBuilder: @escaping @MainActor (SettingsPane, @escaping @MainActor (CGFloat) -> Void) -> AnyView
    ) {
        self.paneBuilder = paneBuilder
        self.defaults = defaults
        self.activation = activation
        self.selectedPane = defaults.string(forKey: Self.paneKey)
            .flatMap(SettingsPane.init(rawValue:)) ?? .general
        super.init()
    }

    /// Shows the window, creating it on first use. Promotes the dockless accessory app to `.regular`
    /// via `ActivationPolicyCoordinator` so the window reliably comes to front and becomes key while
    /// another app is active; `windowWillClose` releases the hold.
    func show() {
        if window == nil {
            buildWindow()
        }
        guard let window else { return }
        activation.acquire(.settingsWindow, reason: "settings window opened")
        // `makeKeyAndOrderFront` does not pull a window back out of the Dock, so a minimized
        // Settings window would make every entry point look dead.
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Window construction

    private func buildWindow() {
        let hosting = NSHostingController(rootView: paneRoot(selectedPane))
        // The controller owns all sizing (remembered per-pane heights + the content-height callback);
        // letting the hosting controller also push its ideal size would fight that single owner.
        hosting.sizingOptions = []
        self.hosting = hosting

        let window = SettingsWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SettingsPaneHost.contentWidth,
                height: rememberedHeight(for: selectedPane)
            ),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        // A settings window has nothing to restore (its state is UserDefaults), and the restoration
        // machinery would keep the closed window alive — defeating the close-means-teardown design.
        window.isRestorable = false
        window.delegate = self
        window.title = selectedPane.title
        window.contentViewController = hosting
        // Follows the app-wide theme override automatically: `AppearanceSetting.applyCurrent()` sets
        // `NSApp.appearance`, which every regular window inherits (only the popover panel needs the
        // explicit per-window pin).

        let toolbar = NSToolbar(identifier: "RunwaySettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .preference
        toolbar.selectedItemIdentifier = selectedPane.toolbarItemIdentifier

        self.window = window
        // Fresh window, fresh animation state — a stale target from a previous window's life would
        // make the dedupe guard skip this first sizing.
        targetContentHeight = 0
        setContentHeight(rememberedHeight(for: selectedPane), animated: false)
        if let topLeft = savedTopLeft() {
            window.setFrameTopLeftPoint(topLeft)
            // The saved point can sit too low for this pane's height (or come from a rearranged
            // display) — order-front only keeps the title bar visible, not the bottom controls.
            window.setFrame(constrainedToScreen(window.frame), display: false)
        } else {
            window.center()
        }
        AppLog.info(.statusItem, "Settings window opened (pane: \(selectedPane.rawValue))")
    }

    private func paneRoot(_ pane: SettingsPane) -> AnyView {
        paneBuilder(pane) { [weak self] height in
            self?.paneContentHeightChanged(pane, height)
        }
    }

    // MARK: - Pane selection

    func selectPane(_ pane: SettingsPane) {
        guard pane != selectedPane else { return }
        selectedPane = pane
        defaults.set(pane.rawValue, forKey: Self.paneKey)
        guard let window, let hosting else { return }
        window.title = pane.title
        // AppKit only tracks selection for genuine toolbar clicks; pin it so a programmatic
        // selection (or any missed click bookkeeping) can't leave the highlight on the old pane.
        window.toolbar?.selectedItemIdentifier = pane.toolbarItemIdentifier
        hosting.rootView = paneRoot(pane)
        // Resize to the pane's remembered height immediately (System Settings-style animated frame
        // change); the content-height callback then corrects it only if the content changed since the
        // pane was last shown.
        setContentHeight(rememberedHeight(for: pane), animated: true)
    }

    @objc private func selectPaneFromToolbar(_ sender: NSToolbarItem) {
        guard let pane = SettingsPane(rawValue: sender.itemIdentifier.rawValue) else { return }
        selectPane(pane)
    }

    // MARK: - Sizing

    /// The pane's content reported its intrinsic height (initial layout or an in-pane change like an
    /// error notice or the iCloud device list appearing). Remember it and follow it.
    func paneContentHeightChanged(_ pane: SettingsPane, _ height: CGFloat) {
        guard pane == selectedPane, height > 1 else { return }
        // Persist the raw measured height and clamp at use time so a smaller display's cap does not
        // stick after moving to a larger display.
        defaults.set(Double(height), forKey: Self.heightKey(for: pane))
        let targetWindow = window
        // The geometry callback can fire inside a SwiftUI layout pass; resizing the window there
        // would re-enter the same layout. Defer one runloop turn — on a plain open the remembered
        // height already matches and the deferred call is a no-op.
        Task { @MainActor [weak self] in
            guard let self, self.selectedPane == pane, self.window === targetWindow else { return }
            self.setContentHeight(height, animated: true)
        }
    }

    /// The content height the window is at or animating toward. Deduping against this instead of
    /// the mid-flight live frame prevents a duplicate measurement from restarting an active resize.
    private(set) var targetContentHeight: CGFloat = 0

    /// Resizes the window's content region with the top-left corner anchored. Uses non-blocking
    /// `NSAnimationContext` + `animator()` rather than blocking `setFrame(_:display:animate:)` so
    /// mid-flight retargets animate smoothly alongside SwiftUI layout.
    private func setContentHeight(_ height: CGFloat, animated: Bool) {
        guard let window else { return }
        let clamped = clampedContentHeight(height)
        guard abs(clamped - targetContentHeight) > 0.5 else { return }
        targetContentHeight = clamped
        let contentRect = NSRect(
            origin: .zero,
            size: NSSize(width: SettingsPaneHost.contentWidth, height: clamped)
        )
        var frame = window.frameRect(forContentRect: contentRect)
        // Top-left anchored, like every macOS settings window — then constrained so the grown bottom
        // edge can't land below the usable screen (AppKit does not constrain programmatic setFrame,
        // and a non-resizable window with off-screen controls is unusable until dragged).
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        frame = constrainedToScreen(frame)
        if animated, window.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().setFrame(frame, display: true)
            }
        } else {
            window.setFrame(frame, display: true)
        }
    }

    /// Caps a pane at the display's usable height; past the cap the pane's own scroll view takes
    /// over. The title bar + toolbar chrome is measured exactly (a zero-height content rect's frame
    /// is pure chrome), so a maxed-out pane still fits the whole window on screen.
    private func clampedContentHeight(_ raw: CGFloat) -> CGFloat {
        let visible = (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let chrome = window.map {
            $0.frameRect(forContentRect: NSRect(
                origin: .zero,
                size: NSSize(width: SettingsPaneHost.contentWidth, height: 0)
            )).height
        } ?? 100
        return min(max(raw, Self.minimumContentHeight), visible - chrome)
    }

    /// Shifts a frame back inside the usable screen: lifts it when its bottom would fall below the
    /// visible area (a taller pane on a low-positioned window), keeps the title bar under the menu
    /// bar, and pulls it back horizontally (a saved position from a disconnected or rearranged
    /// display would otherwise reopen the non-resizable window fully off-screen — AppKit's
    /// order-front constraint doesn't cover X). Height is already capped to fit; on a display
    /// narrower than the window the left edge wins.
    private func constrainedToScreen(_ rawFrame: NSRect) -> NSRect {
        guard let visible = (window?.screen ?? NSScreen.main)?.visibleFrame else { return rawFrame }
        var frame = rawFrame
        if frame.minY < visible.minY {
            frame.origin.y = visible.minY
        }
        if frame.maxY > visible.maxY {
            frame.origin.y = visible.maxY - frame.height
        }
        frame.origin.x = max(min(frame.minX, visible.maxX - frame.width), visible.minX)
        return frame
    }

    private func rememberedHeight(for pane: SettingsPane) -> CGFloat {
        let stored = defaults.double(forKey: Self.heightKey(for: pane))
        return stored > 0 ? clampedContentHeight(CGFloat(stored)) : Self.defaultContentHeight
    }

    private static func heightKey(for pane: SettingsPane) -> String {
        "runway.settings.height.\(pane.rawValue)"
    }

    // MARK: - Position memory

    private func savedTopLeft() -> NSPoint? {
        guard defaults.object(forKey: Self.topLeftXKey) != nil,
              defaults.object(forKey: Self.topLeftYKey) != nil else { return nil }
        return NSPoint(
            x: defaults.double(forKey: Self.topLeftXKey),
            y: defaults.double(forKey: Self.topLeftYKey)
        )
    }

    // MARK: - NSWindowDelegate

    /// The height cap belongs to the display, so dragging the open window onto a different (e.g.
    /// shorter) screen re-derives the current pane's height there — otherwise a window sized on a
    /// tall display would keep its bottom controls stranded past a shorter display's edge, with the
    /// pane's scroll view none the wiser. Un-animated: this fires mid-drag, and an animation would
    /// fight the user's hand.
    func windowDidChangeScreen(_ notification: Notification) {
        setContentHeight(rememberedHeight(for: selectedPane), animated: false)
    }

    /// The whole point of the teardown: a closed Settings window keeps no SwiftUI tree, no hosting
    /// view, and no window — reopening rebuilds one pane from the live stores in a few milliseconds.
    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = window else { return }
        let closingHosting = hosting
        defaults.set(Double(closingWindow.frame.minX), forKey: Self.topLeftXKey)
        defaults.set(Double(closingWindow.frame.maxY), forKey: Self.topLeftYKey)
        // Undo `show()`'s promotion. The coordinator only drops to `.accessory` once no other
        // surface (a live Sparkle update window) still holds the front.
        activation.release(.settingsWindow)
        closingWindow.delegate = nil
        // Clear controller references synchronously so an immediate `show()` builds a fresh window
        // instead of re-showing the closing one; defer only detaching the closing window's bridge.
        self.window = nil
        self.hosting = nil
        self.targetContentHeight = 0
        Task { @MainActor in
            closingWindow.toolbar = nil
            closingWindow.contentViewController = nil
            _ = closingHosting
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let pane = SettingsPane(rawValue: itemIdentifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = pane.title
        item.image = NSImage(systemSymbolName: pane.systemSymbol, accessibilityDescription: pane.title)
        item.target = self
        item.action = #selector(selectPaneFromToolbar(_:))
        return item
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsPane.allCases.map(\.toolbarItemIdentifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
}

private extension SettingsPane {
    var toolbarItemIdentifier: NSToolbarItem.Identifier {
        NSToolbarItem.Identifier(rawValue)
    }
}
