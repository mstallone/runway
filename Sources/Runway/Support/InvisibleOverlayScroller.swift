import SwiftUI
import AppKit

extension View {
    /// Hides the enclosing `NSScrollView`'s vertical scrollbar while preserving the macOS 26 scroll
    /// edge effect (which disappears under `.scrollIndicators(.hidden)`). Forces `.overlay` style
    /// and sets `alphaValue = 0` on the existing scroller; do not replace `verticalScroller`, as
    /// assigning a custom `NSScroller` switches AppKit to `NSScroller.Style.legacy` and reserves a
    /// ~17pt gutter. Apply to content inside a `ScrollView`.
    func invisibleOverlayScroller() -> some View {
        background(InvisibleOverlayScroller())
    }
}

/// Reaches the enclosing `NSScrollView` (this sits inside the scroll content, so `enclosingScrollView`
/// resolves) and makes its overlay scroller invisible. Re-applies when the system scroller style
/// changes — e.g. plugging in a mouse — since AppKit may recreate the scroller and reset its alpha.
private struct InvisibleOverlayScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> ScrollerView { ScrollerView() }

    func updateNSView(_ nsView: ScrollerView, context: Context) {
        nsView.apply()
    }

    final class ScrollerView: NSView {
        private var styleObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let styleObserver {
                NotificationCenter.default.removeObserver(styleObserver)
                self.styleObserver = nil
            }
            guard window != nil else { return }
            apply()
            // `enclosingScrollView` may not be wired up until the current layout pass commits.
            DispatchQueue.main.async { [weak self] in self?.apply() }
            styleObserver = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
        }

        /// Idempotent: safe to call repeatedly from `updateNSView` and the style-change observer.
        func apply() {
            guard let scrollView = enclosingScrollView else { return }
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.scrollerStyle = .overlay
            scrollView.verticalScroller?.alphaValue = 0
        }
    }
}
