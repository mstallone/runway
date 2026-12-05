import SwiftUI

/// Popover navigation chrome. Keyed on the screen of the page it sits on (never the destination,
/// `layout.screen`) — during the screen-switch push both pages are briefly mounted, and each must
/// keep drawing its own bar as it travels (see `DashboardView.screenView`).
struct PopoverTopBar: View {
    let screen: PopoverScreen
    let layout: LayoutStore
    let height: CGFloat
    let horizontalPadding: CGFloat
    let onRequestResetAll: () -> Void

    /// Read for the live card name, so a renamed card's Customize detail title follows the rename.
    @Environment(AppContainer.self) private var container

    @ViewBuilder
    var body: some View {
        switch screen {
        case .dashboard:
            EmptyView()
        case .customize:
            if let providerID = layout.customizeProviderID {
                navigationBar(title: customizeTitle, back: customizeBack) {
                    resetButton(for: providerID)
                }
            } else {
                navigationBar(title: customizeTitle, back: customizeBack) {
                    resetAllButton
                }
            }
        }
    }

    private var customizeTitle: String {
        layout.customizeProviderID.flatMap { id in
            layout.provider(id: id).map { container.displayName(for: $0) }
        } ?? "Customize"
    }

    private func customizeBack() {
        if layout.customizeProviderID != nil {
            withAnimation(Motion.spring) { layout.customizeProviderID = nil }
        } else {
            withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
        }
    }

    private func navigationBar<Trailing: View>(
        title: String,
        back: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        ZStack {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .frame(maxWidth: .infinity)

            HStack(spacing: 0) {
                backButton(action: back)
                Spacer(minLength: 8)
                trailing()
            }
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .barGlass()
    }

    private func backButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Back", systemImage: "chevron.backward")
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
        }
        .glassButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .hoverTooltip("Back")
        .accessibilityLabel("Back")
    }

    private func resetButton(for providerID: String) -> some View {
        Button {
            withAnimation(Motion.spring) { layout.resetProvider(providerID) }
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .glassButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .hoverTooltip("Reset \(layout.provider(id: providerID).map { container.displayName(for: $0) } ?? providerID)")
        .accessibilityLabel("Reset")
    }

    private var resetAllButton: some View {
        Button(action: onRequestResetAll) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .glassButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .hoverTooltip("Reset All Customization")
        .accessibilityLabel("Reset All Customization")
    }
}
