import SwiftUI

/// Shared vertical scroll container for the popover screens. Uses an invisible overlay scroller
/// (do not hide indicators with SwiftUI's `.scrollIndicators(.hidden)`, which removes the scroller
/// and disables the soft scroll-edge blur). Reports intrinsic content height directly to
/// `PanelHeightCoordinator` via `onGeometryChange` instead of a `PreferenceKey` to avoid per-frame
/// key-view-loop rebuilds during animated height morphs.
struct PopoverScrollView<Content: View>: View {
    let heightCoordinator: PanelHeightCoordinator
    let screen: PopoverScreen
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView(.vertical) {
            content
                .invisibleOverlayScroller()
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    guard height > 0 else { return }
                    heightCoordinator.setScrollContent(height, for: screen)
                }
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}
