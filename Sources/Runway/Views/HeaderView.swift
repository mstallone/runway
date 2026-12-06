import AppKit
import SwiftUI

/// Dashboard footer's trailing gear menu button (Customize, Settings, Memory, Share Screenshot,
/// Updates, About, Quit). Uses `.buttonStyle(.plain)` with `interactiveGlass(in: Circle())` on the
/// container so custom chrome owns the circle. Shortcuts (`⌘,`, `⌘M`, `⏎`) are handled globally by
/// `PopoverKeyReader` when the menu is closed and by the menu items while open; `⌘Q` is menu-only.
struct HeaderView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(UpdaterController.self) private var updater
    @Environment(PopoverTransparencyStore.self) private var transparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverIsVisible) private var popoverIsVisible

    @State private var isHovered = false

    /// Control diameter, so the gear matches the footer's other chrome.
    private static let controlHeight: CGFloat = 28

    /// The gear menu button on one glass circle.
    var body: some View {
        optionsButton
            .fixedSize()
            // Hover highlight inside the circle — drawn over the glass, under the glyph — so the
            // gear reads as hoverable even where the glass shimmer alone is too subtle (and on
            // macOS 15, where the frosted fallback has no hover response at all).
            .background {
                Circle().fill(Color.primary.opacity(isHovered ? 0.08 : 0))
            }
            .interactiveGlass(
                in: Circle(),
                reinforced: transparency.effectiveStyle.needsChromeLegibilityBacking
            )
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovered)
            // `NSPanel.orderOut` retains this SwiftUI tree and may not deliver a hover exit, so
            // clear the hover at the panel's authoritative close signal.
            .onChange(of: popoverIsVisible) { _, isVisible in
                if !isVisible { isHovered = false }
            }
            // This view is conditionally removed with the footer on Customize, and a removed view
            // gets no hover exit — reset here so the gear can't remount pre-highlighted.
            .onDisappear { isHovered = false }
    }

    /// The options pull-down: a bare gear glyph. `.menuStyle(.button)` + `.buttonStyle(.plain)` strip
    /// the menu chrome so `interactiveGlass` owns the surface; `.menuIndicator(.hidden)` drops the
    /// built-in arrow — the gear alone is the affordance.
    private var optionsButton: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Self.controlHeight, height: Self.controlHeight)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Options")
    }

    /// Options menu items. Key equivalents display shortcuts and fire while the menu is open;
    /// `PopoverKeyReader` handles and consumes them when closed so they do not double-fire.
    @ViewBuilder
    private var menuItems: some View {
        Button { withAnimation(Motion.modeSwitch) { layout.screen = .customize } } label: {
            Label("Customize", systemImage: "slider.horizontal.3")
        }
        .keyboardShortcut(.return, modifiers: [])

        Button { SettingsWindowLink.open() } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .keyboardShortcut(",")

        Button { MemoryWindowLink.open() } label: {
            Label("Memory", systemImage: "brain")
        }
        .keyboardShortcut("m")

        Divider()

        shareScreenshotMenu

        Button { updater.checkForUpdates() } label: {
            Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
        }
        .disabled(!updater.canCheckForUpdates)

        Divider()

        Link(destination: URL(string: "https://github.com/mstallone/runway/issues/new/choose")!) {
            Label("Report an Issue…", systemImage: "ladybug")
        }

        Button { AboutPanel.present() } label: {
            Label("About Runway", systemImage: "info.circle")
        }
        Button(role: .destructive) { NSApplication.shared.terminate(nil) } label: {
            Label("Quit Runway", systemImage: "power")
        }
        .keyboardShortcut("q") // ⌘Q — unowned elsewhere, so safe to register on the item.
    }

    /// Share Screenshot submenu listing each visible dashboard provider.
    @ViewBuilder
    private var shareScreenshotMenu: some View {
        let groups = layout.dashboardGroups(dataStore: dataStore)
        Menu {
            if groups.isEmpty {
                // No provider is showing anything to screenshot — grey the item out instead of offering
                // an empty submenu.
                Button("No Enabled Providers") {}
                    .disabled(true)
            } else {
                ForEach(groups) { group in
                    Button(container.displayName(for: group.provider)) { shareCard(group) }
                }
            }
        } label: {
            Label("Share Screenshot", systemImage: "square.and.arrow.up")
        }
    }

    /// Renders the provider's share card using the popover's `colorScheme` and copies it to the clipboard.
    private func shareCard(_ group: ProviderGroup) {
        ShareCardRenderer.share(
            group: group,
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme,
            displayName: container.displayName(for: group.provider)
        )
    }
}
