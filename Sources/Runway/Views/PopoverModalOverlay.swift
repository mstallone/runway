import SwiftUI

/// In-panel modals presented inside `DashboardView`'s visual panel frame instead of AppKit sheets.
///
/// `MenuBarPanel` opens at the screen-clamped maximum height and never resizes while open so SwiftUI
/// can animate the visible panel height smoothly (`PanelHeightController`). Native SwiftUI `.alert`
/// attaches an AppKit sheet to that full-height window, which paints its dimmed scrim into the
/// transparent headroom below the footer and centers the alert against the window instead of the
/// visible view. Rendering these alerts as an overlay inside the visual panel's height frame and
/// rounded clip keeps the scrim and centering locked to the visible view without resizing the window.
enum PopoverModal: Equatable {
    case renameCard(cardID: String)
    case resetAllCustomization

    /// Whether this modal still belongs to the visible popover screen. Leaving the dashboard dismisses
    /// Rename; leaving the Customize provider list (to the dashboard or an L2 provider detail) dismisses
    /// Reset All so a destructive confirmation can't reappear stale.
    func isValid(on screen: PopoverScreen, customizeProviderID: String?) -> Bool {
        switch self {
        case .renameCard:
            screen == .dashboard
        case .resetAllCustomization:
            screen == .customize && customizeProviderID == nil
        }
    }
}

/// Dimmed backdrop and centered macOS-style alert card sized strictly to its container (the visual
/// panel frame in `DashboardView`).
struct PopoverModalOverlay: View {
    private enum FocusTarget: Hashable {
        case renameField
        case cancelButton
    }

    let modal: PopoverModal
    @Binding var renameDraft: String
    let onConfirmRename: (_ cardID: String) -> Void
    let onConfirmResetAll: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedTarget: FocusTarget?

    /// Matches native macOS alert width inside the 320pt popover (30pt horizontal breathing room).
    static let cardWidth: CGFloat = 260

    var body: some View {
        ZStack {
            // Absorb pointer events across the visual panel so clicks and hovers cannot reach cards
            // behind the modal. Outside-panel clicks (including the transparent window headroom below)
            // still reach `PanelOutsideClickMonitor` and dismiss the popover normally.
            scrimColor
                .contentShape(Rectangle())
                .onTapGesture {}
                .transition(.opacity)

            alertCard
                .frame(width: Self.cardWidth)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .transition(.scaleOrInstant(scale: 0.94))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityAddTraits(.isModal)
        .task(id: modal) {
            // Defer one main-actor turn so a closing right-click NSMenu finishes returning key
            // focus to `MenuBarPanel` before the modal claims first responder.
            await Task.yield()
            switch modal {
            case .renameCard:
                focusedTarget = .renameField
            case .resetAllCustomization:
                focusedTarget = .cancelButton
            }
        }
    }

    private var scrimColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.45)
            : Color.black.opacity(0.18)
    }

    @ViewBuilder
    private var alertCard: some View {
        switch modal {
        case .renameCard(let cardID):
            modalCard(
                title: "Rename Card",
                message: "Leave the name empty to go back to the default.",
                confirmTitle: "Rename",
                isDestructive: false,
                onConfirm: { onConfirmRename(cardID) }
            ) {
                TextField("Name", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($focusedTarget, equals: .renameField)
                    .onSubmit { onConfirmRename(cardID) }
                    .padding(.top, 12)
            }
        case .resetAllCustomization:
            modalCard(
                title: "Reset All Customization?",
                message: "Turns providers back on for the tools you have installed and resets every provider's metrics and order. Are you sure?",
                confirmTitle: "Reset All",
                isDestructive: true,
                onConfirm: onConfirmResetAll
            ) {
                EmptyView()
            }
        }
    }

    private func modalCard<ExtraContent: View>(
        title: String,
        message: String,
        confirmTitle: String,
        isDestructive: Bool,
        onConfirm: @escaping () -> Void,
        @ViewBuilder extraContent: () -> ExtraContent
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)

            Text(message)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)

            extraContent()

            HStack(spacing: 10) {
                Button(action: onCancel) {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                }
                .focused($focusedTarget, equals: .cancelButton)
                .glassButtonStyle(prominent: false)
                .buttonBorderShape(.capsule)
                .controlSize(.large)

                Button(role: isDestructive ? .destructive : nil, action: onConfirm) {
                    Text(confirmTitle)
                        .frame(maxWidth: .infinity)
                }
                .glassButtonStyle(prominent: true)
                .tint(isDestructive ? .red : nil)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
            }
            .padding(.top, 16)
        }
        .padding(18)
        .modalAlertCard()
    }
}
