import SwiftUI

/// Two-level Customize screen: provider list (L1) and provider detail (L2), driven by
/// `layout.customizeProviderID` so Esc and popover-close resets share one route state. Owns the
/// scroll container and `ReorderFrameStore` used by L1/L2 `DragGesture` reordering.
struct CustomizeView: View {
    @Environment(LayoutStore.self) private var layout
    /// Reduce Motion swaps the L1↔L2 slide for a crossfade — see `masterDetailTransition`.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The auto-fit height sink this screen's scroll content reports into (owned by `DashboardView`).
    let heightCoordinator: PanelHeightCoordinator
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?

    @State private var rowFrames = ReorderFrameStore()

    var body: some View {
        PopoverScrollView(heightCoordinator: heightCoordinator, screen: .customize) {
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
        }
        // The transient star/denial pill floats above the Customize content — the same capsule style
        // as the dashboard's "Copied to clipboard" share pill. Green for a successful star/unstar,
        // orange for the per-provider cap denial.
        .overlay(alignment: .bottom) {
            if layout.customizationNotice != nil {
                customizationNoticePill
                    .padding(.bottom, 12)
            }
        }
        .animation(Motion.spring, value: layout.customizationNotice)
        .animation(Motion.spring, value: layout.customizationNoticeTrigger)
    }

    private var customizationNoticePill: some View {
        let isNotice = layout.customizationNoticeTone == .notice
        return TransientPill(
            systemImage: isNotice ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
            text: layout.customizationNotice ?? "",
            tint: isNotice ? Theme.notice : Theme.positive,
            trigger: layout.customizationNoticeTrigger,
            showsShadow: false
        )
    }

    @ViewBuilder
    private var content: some View {
        if let id = layout.customizeProviderID {
            CustomizeProviderDetailView(
                providerID: id,
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift,
                rowFrames: rowFrames
            )
            .transition(masterDetailTransition(edge: .trailing))
        } else {
            CustomizeProviderListView(
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift,
                rowFrames: rowFrames
            )
            .transition(masterDetailTransition(edge: .leading))
        }
    }

    /// L1/L2 push transition. Under Reduce Motion, swaps via `.identity` rather than `.opacity` so
    /// translucent `cardSurface()` materials do not composite off-backdrop and flash near-white.
    private func masterDetailTransition(edge: Edge) -> AnyTransition {
        reduceMotion ? .identity : .move(edge: edge)
    }
}
