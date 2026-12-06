import AppKit
import SwiftUI

/// Custom hover tooltip rendered in a borderless, non-activating, click-through `NSPanel` anchored
/// above the hovered item. Using a separate panel lets tooltips float outside the popover and scroll
/// view bounds. The panel sits one window level above `.popUpMenu` so clicking the popover cannot bury
/// it behind the popover, and never takes key/activation so it does not dismiss the transient popover.
/// Call `HoverTooltips.dismissAll()` when the popover hides.

extension View {
    /// Shows `text` in a hover tooltip after a short delay, anchored above the hovered item. `nil` or empty
    /// shows nothing, so call sites can pass an optional and get no tooltip when it is blank. The
    /// text is also exposed as an accessibility hint — the part `.help()` gave VoiceOver.
    func hoverTooltip(_ text: String?) -> some View {
        modifier(HoverTooltipModifier(content: text.flatMap { $0.isEmpty ? nil : .text($0) }))
    }

    /// The same tooltip — same dwell, same placement, no animation, click-through — showing a
    /// tile's detail card (label/value pairs) instead of a line of text. Note-only details ride
    /// the standard text bubble; `nil` shows nothing.
    func hoverDetail(_ detail: WidgetData.TileDetail?) -> some View {
        let content: TooltipContent? = detail.flatMap { detail in
            if detail.rows.isEmpty {
                return detail.note.flatMap { $0.isEmpty ? nil : .text($0) }
            }
            return .detail(detail)
        }
        return modifier(HoverTooltipModifier(content: content))
    }
}

/// What a tooltip shows.
enum TooltipContent: Equatable {
    case text(String)
    case detail(WidgetData.TileDetail)

    /// What VoiceOver reads as the target's hint — the part `.help()` gave it.
    var accessibilityHint: String {
        switch self {
        case .text(let text):
            return text
        case .detail(let detail):
            return (detail.rows.map { "\($0.label) \($0.value)" } + [detail.note].compactMap { $0 }).joined(separator: ", ")
        }
    }
}

/// Per-target nesting depth so a nested control's tooltip beats its container's when a hover sits in
/// both (e.g. the clear button inside the Settings shortcut field). Each target bumps it for its
/// descendants; `TooltipPresenter` shows the deepest active one.
private struct TooltipDepthKey: EnvironmentKey {
    static let defaultValue = 0
}

private extension EnvironmentValues {
    var tooltipDepth: Int {
        get { self[TooltipDepthKey.self] }
        set { self[TooltipDepthKey.self] = newValue }
    }
}

/// Turns every `hoverTooltip` in the subtree into a no-op. Share-card exports set this: `ImageRenderer`
/// can't draw AppKit-backed views, so the tooltip's invisible `NSViewRepresentable` anchor would
/// rasterize as the yellow "unsupported platform view" placeholder over the exported card.
private struct TooltipsDisabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var hoverTooltipsDisabled: Bool {
        get { self[TooltipsDisabledKey.self] }
        set { self[TooltipsDisabledKey.self] = newValue }
    }
}

/// Weak handle to the hovered target's backing `NSView`. The presenter resolves it to a screen rect
/// lazily at show time (no continuous geometry publishing, and still correct if the popover moved).
@MainActor
final class TooltipAnchor {
    weak var view: NSView?
    nonisolated init() {}

    /// Whether the anchor's backing view is currently hosted in a visible window.
    var isWindowVisible: Bool {
        view?.window?.isVisible == true
    }

    /// The target's frame in Cocoa screen coordinates, or `nil` once the view is gone, windowless,
    /// or its hosting window is hidden.
    var screenRect: NSRect? {
        guard let view, let window = view.window, window.isVisible else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

/// Invisible background view whose only job is to hand its `NSView` (sized to the hover target by
/// `.background`) to the anchor. Hit-test transparent so it can never swallow the hover or clicks.
private struct TooltipAnchorView: NSViewRepresentable {
    let anchor: TooltipAnchor
    let onAttach: @MainActor () -> Void

    private final class PassthroughView: NSView {
        var anchor: TooltipAnchor?
        var onAttach: (@MainActor () -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            anchor?.view = self
            onAttach?()
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView()
        view.anchor = anchor
        view.onAttach = onAttach
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let view = nsView as? PassthroughView {
            view.anchor = anchor
            view.onAttach = onAttach
        }
        anchor.view = nsView
    }
}

private struct HoverTooltipModifier: ViewModifier {
    let content: TooltipContent?
    @Environment(\.tooltipDepth) private var depth
    @Environment(\.hoverTooltipsDisabled) private var disabled
    /// Stable per-target identity, so the presenter can track which targets are currently hovered and
    /// drop this one on exit.
    @State private var id = UUID()
    /// Tracks the target's backing view so the presenter can anchor the bubble to the item itself.
    @State private var anchor = TooltipAnchor()
    /// Whether the cursor is currently inside this target, paired with the presenter's dismiss
    /// generation at hover entry so `dismissAll()` invalidates stale hover state without needing
    /// per-view observation.
    @State private var isHovering = false
    @State private var hoverGeneration: UInt64 = 0

    @ViewBuilder
    func body(content view: Content) -> some View {
        if disabled {
            // Off-screen renders (share cards): no anchor view, no hover tracking — an AppKit-backed
            // anchor would rasterize as a placeholder artifact in the exported PNG.
            view
        } else {
            decorated(view)
        }
    }

    private func decorated(_ view: Content) -> some View {
        view
            // Descendants nest one level deeper, so a child target outranks this one when a hover sits
            // inside both.
            .environment(\.tooltipDepth, depth + 1)
            // Mount the invisible AppKit anchor only when this view actually carries tooltip content,
            // keeping rows without tooltips free of extra NSView representables during layoutSubtree.
            .background {
                if content != nil {
                    TooltipAnchorView(anchor: anchor, onAttach: syncPresenter)
                }
            }
            .accessibilityHint(content?.accessibilityHint ?? "")
            // Continuous (not plain `onHover`) so the presenter always has the live hover state; it
            // reads the cursor itself at show time, so the reported location is unused here.
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    isHovering = true
                    hoverGeneration = TooltipPresenter.shared.dismissGeneration
                    syncPresenter()
                case .ended:
                    // Always exit, regardless of `content`: if it went nil while hovered,
                    // a guarded-out `.ended` would leave this target in the presenter and its tooltip
                    // would linger.
                    isHovering = false
                    TooltipPresenter.shared.exit(id: id)
                }
            }
            // Content can change while the cursor sits still (e.g. a meter tooltip refreshing to a no-tip
            // state on its 30s tick), with no hover event to react to — reconcile so the bubble updates
            // or clears.
            .onChange(of: content) { syncPresenter() }
            // A row can be torn down (scroll, screen switch, popover close) without an `.ended`, so
            // clear our entry here too or the panel could linger.
            .onDisappear {
                isHovering = false
                TooltipPresenter.shared.exit(id: id)
            }
    }

    /// Reflect the current hover state into the presenter: show this target's text while hovered, drop
    /// it when there's no text. A no-op when not hovered (so a text change off-hover does nothing).
    private func syncPresenter() {
        guard isHovering else { return }
        guard hoverGeneration == TooltipPresenter.shared.dismissGeneration else {
            isHovering = false
            return
        }
        if let content {
            TooltipPresenter.shared.enter(id: id, content: content, depth: depth, anchor: anchor)
        } else {
            TooltipPresenter.shared.exit(id: id)
        }
    }
}

/// Owns the single reused tooltip panel and decides which hovered target is shown. Main-actor isolated:
/// every entry point is a SwiftUI hover callback (already on the main actor) and it only touches AppKit.
@MainActor
final class TooltipPresenter {
    static let shared = TooltipPresenter()

    private struct Target {
        let content: TooltipContent
        let depth: Int
        let anchor: TooltipAnchor
    }

    /// Monotonic counter bumped on every `dismissAll()` so retained views whose window hid without
    /// firing hover-exit invalidate their local `isHovering` state on the next content update.
    private(set) var dismissGeneration: UInt64 = 0
    /// Targets the cursor is currently inside. More than one only while a hover sits in both a child
    /// and its container; the deepest wins.
    private var active: [UUID: Target] = [:]
    /// The target currently on screen (and its content, to detect a live change), and the one a
    /// pending reveal is scheduled for.
    private(set) var shownID: UUID?
    private(set) var shownContent: TooltipContent?
    private var pendingID: UUID?
    private var revealTask: Task<Void, Never>?

    /// Consistent hover dwell before showing any new tooltip; no instant reshow on siblings so
    /// sweeping across dense rows does not flash bursts of tooltips.
    private let revealDelay: Duration

    /// Vertical gap between the bubble and the anchor rect.
    private let anchorGap: CGFloat = 10

    /// Maximum bubble width before wrapping; kept below the 320pt popover width.
    private let maxTooltipWidth: CGFloat = 280

    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    private let panel = NonKeyPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],   // set once at init; toggling later desyncs activation
        backing: .buffered,
        defer: false
    )

    init(revealDelay: Duration = .milliseconds(400)) {
        self.revealDelay = revealDelay
        // Configure the panel up front (not lazily) so the hosting view is in a window from the start
        // and `fittingSize` measures correctly on the first show. Default sizing options stay on so the
        // host has an intrinsic size to report; the bubble reports a determinate size (`.fixedSize()`, or
        // a fixed width plus `fixedSize(vertical:)` once wrapped), so that equals the size we set and the
        // host can't grow the panel out from under us.
        panel.isFloatingPanel = true
        // One level above `.popUpMenu` so clicking the popover cannot reorder it over the tooltip.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true                   // click-through; never intercepts the hover
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true                            // window shadow follows the bubble's rounded shape
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.animationBehavior = .none
        panel.contentView = host
    }

    func enter(id: UUID, content: TooltipContent, depth: Int, anchor: TooltipAnchor) {
        guard anchor.isWindowVisible else {
            exit(id: id)
            return
        }
        active[id] = Target(content: content, depth: depth, anchor: anchor)
        refresh()
    }

    func exit(id: UUID) {
        guard active[id] != nil else { return }
        active[id] = nil
        refresh()
    }

    /// Clear everything. Called when the popover closes: its SwiftUI tree (and our hover state) survives
    /// `orderOut`, so no `.ended`/`.onDisappear` fires for a target the cursor was resting on, and a
    /// shown tooltip would otherwise orphan on screen with a pending reveal possibly firing afterward.
    func dismissAll() {
        dismissGeneration &+= 1
        active.removeAll()
        cancelPending()
        hide()
    }

    /// Reconcile the panel with the deepest active target. Cheap and idempotent, so the per-pixel
    /// `onContinuousHover` calls mostly hit an early return.
    private func refresh() {
        guard let top = active.max(by: { $0.value.depth < $1.value.depth }) else {
            cancelPending()
            hide()
            return
        }
        if shownID == top.key {                     // already the right target on screen
            if shownContent != top.value.content {  // it changed live — re-present, don't reposition away
                if present(top.value) {
                    shownContent = top.value.content
                }
            }
            return
        }
        // A hovered descendant outranks the parent already on screen: hand off immediately, since the
        // dwell was already earned on the parent (e.g. the clear button inside the Settings shortcut
        // field). Reading `active[shownID]` ties this to the shown target still being hovered, so
        // "deeper" means a genuine parent→child handoff, not a stale depth comparison.
        if let shownID, let shown = active[shownID], top.value.depth > shown.depth {
            cancelPending()
            if present(top.value) {
                self.shownID = top.key
                shownContent = top.value.content
            }
            return
        }
        // Any other switch (a same-depth sibling or a shallower target) hides the current bubble and
        // makes the new target re-earn the full dwell, so sweeping across sibling labels while one is
        // up doesn't retarget the tooltip on every pass.
        if shownID != nil {
            hide()
        }
        if pendingID == top.key { return }          // already scheduled for this target
        cancelPending()
        pendingID = top.key
        let id = top.key
        let delay = revealDelay
        revealTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pendingID = nil
            self.revealTask = nil
            guard let target = self.active[id] else { return }
            guard target.anchor.isWindowVisible else {
                self.active[id] = nil
                self.refresh()
                return
            }
            if self.present(target) {
                self.shownID = id
                self.shownContent = target.content
            }
        }
    }

    private func cancelPending() {
        revealTask?.cancel()
        revealTask = nil
        pendingID = nil
    }

    private func hide() {
        shownID = nil
        shownContent = nil
        if panel.isVisible { panel.orderOut(nil) }
    }

    var isPanelVisible: Bool { panel.isVisible }

    @discardableResult
    private func present(_ target: Target) -> Bool {
        guard let anchorRect = target.anchor.screenRect else {
            hide()
            return false
        }
        let size = measuredSize(for: target)
        panel.setContentSize(size)
        panel.setFrameOrigin(origin(for: size, anchor: anchorRect))
        panel.orderFrontRegardless()                   // show without activating the app or taking key
        return true
    }

    /// Measures the bubble at its natural single-line width; if wider than `maxTooltipWidth`,
    /// binary-searches the narrowest width that keeps the same wrapped line count to balance line
    /// lengths and prevent orphan words. Leaves the final view installed on `host.rootView`.
    private func measuredSize(for target: Target) -> CGSize {
        func fit(_ view: some View) -> CGSize {
            host.rootView = AnyView(view)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        let text: String
        switch target.content {
        case .text(let string):
            text = string
        case .detail(let detail):
            // A detail card sizes snugly to its Grid columns, so its fitting size is final.
            return fit(TileDetailBubble(detail: detail))
        }
        func fit(maxTextWidth: CGFloat?) -> CGSize {
            fit(TooltipBubble(text: text, maxTextWidth: maxTextWidth))
        }
        let natural = fit(maxTextWidth: nil)
        guard natural.width > maxTooltipWidth else { return natural }
        let maxTextWidth = maxTooltipWidth - 2 * TooltipBubble.horizontalPadding
        let wrapped = fit(maxTextWidth: maxTextWidth)
        // Height grows monotonically as the width shrinks, so binary-search (to 1pt) the smallest text
        // width whose layout is no taller than the max-width one.
        var tooNarrow: CGFloat = 0
        var fits = maxTextWidth
        while fits - tooNarrow > 1 {
            let mid = (tooNarrow + fits) / 2
            if fit(maxTextWidth: mid).height > wrapped.height {
                tooNarrow = mid
            } else {
                fits = mid
            }
        }
        return fit(maxTextWidth: fits.rounded(.up))
    }

    /// Above the anchor rect and centered on it, clamped to the anchor's screen; flips below the anchor
    /// when it would clip the top. All math in Cocoa screen coordinates (bottom-left origin, y grows
    /// up), matching `convertToScreen` and `NSScreen.visibleFrame`.
    private func origin(for size: CGSize, anchor: NSRect) -> NSPoint {
        var x = anchor.midX - size.width / 2
        var y = anchor.maxY + anchorGap
        // The `contains` leg matters for the cursor fallback's zero-size anchor: an empty rect
        // intersects nothing, so without it clamping would fall back to `NSScreen.main` instead of
        // the screen under the cursor.
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) || $0.frame.contains(anchor.origin) }
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            // Clamp leading edge into the visible frame. The `min` keeps the trailing edge in, the outer
            // `max` keeps the leading edge in even when the bubble is wider than the screen (it would
            // otherwise land off the left edge — a reversed-bounds clamp).
            x = max(visible.minX, min(x, visible.maxX - size.width))
            if y + size.height > visible.maxY {
                y = anchor.minY - anchorGap - size.height
            }
            y = max(y, visible.minY)
        }
        return NSPoint(x: x, y: y)
    }

}

/// Seam for non-SwiftUI code (the status-item controller) to clear any visible tooltip when the popover
/// closes — `TooltipPresenter` is private.
@MainActor
enum HoverTooltips {
    static func dismissAll() { TooltipPresenter.shared.dismissAll() }
}

/// Never becomes key or main, so showing it can't pull focus and dismiss the transient popover.
private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The bubble drawn inside the panel: a solid fill with a hairline border (the popover is opaque, so
/// the tooltip matches it rather than sampling glass). Sizes to its content (`fittingSize` drives the
/// panel size); the panel's window shadow supplies the drop shadow.
private struct TooltipBubble: View {
    let text: String
    /// When set, the text wraps to this width (long tooltips); `nil` keeps it a snug single line.
    let maxTextWidth: CGFloat?

    /// Inner horizontal padding around the text. `TooltipPresenter` subtracts it when deriving the
    /// text wrap width from the bubble's max width.
    static let horizontalPadding: CGFloat = 8

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        label
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, 4)
            .background { shape.fill(Color(nsColor: .windowBackgroundColor)) }
            .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
    }

    @ViewBuilder
    private var label: some View {
        let content = Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
        if let maxTextWidth {
            // A fixed width (not `maxWidth`) so the wrapped height measures deterministically via
            // `fittingSize`; `fixedSize(vertical:)` pins the bubble to that ideal wrapped height.
            content.frame(width: maxTextWidth, alignment: .center)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            content.fixedSize()
        }
    }
}
