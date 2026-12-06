import AppKit
import SwiftUI

/// Dashboard footer's trailing gear menu button (Customize, Settings, Memory, Share Screenshot,
/// Updates, About, Quit). Built lazily via `NativeMenuButton` so opening the popover or refreshing
/// snapshots never evaluates the Share Screenshot submenu while the menu is closed. Shortcuts
/// (`⌘,`, `⌘M`, `⌘Q`, `⏎`) are handled by `PopoverKeyReader` when the menu is closed and by the
/// menu items while open.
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

    /// Lazy native pull-down: the `NSMenu` and its Share Screenshot submenu are constructed only on
    /// click/activation, avoiding eager `dashboardGroups` recomputation on every dashboard render.
    private var optionsButton: some View {
        NativeMenuButton(accessibilityLabel: "Options") {
            makeMenuItems()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Self.controlHeight, height: Self.controlHeight)
                .contentShape(Circle())
        }
        .fixedSize()
    }

    private func makeMenuItems() -> [NSMenuItem] {
        let customize = ClosureMenuItem(
            title: "Customize",
            systemSymbol: "slider.horizontal.3",
            keyEquivalent: "\r",
            keyEquivalentModifierMask: []
        ) {
            withAnimation(Motion.modeSwitch) { layout.screen = .customize }
        }
        let settings = ClosureMenuItem(title: "Settings", systemSymbol: "gearshape", keyEquivalent: ",") {
            SettingsWindowLink.open()
        }
        let memory = ClosureMenuItem(title: "Memory", systemSymbol: "brain", keyEquivalent: "m") {
            MemoryWindowLink.open()
        }
        let updates = ClosureMenuItem(title: "Check for Updates…", systemSymbol: "arrow.triangle.2.circlepath") {
            updater.checkForUpdates()
        }
        updates.isEnabled = updater.canCheckForUpdates

        let reportIssue = ClosureMenuItem(title: "Report an Issue…", systemSymbol: "ladybug") {
            if let url = URL(string: "https://github.com/mstallone/runway/issues/new/choose") {
                NSWorkspace.shared.open(url)
            }
        }
        let about = ClosureMenuItem(title: "About Runway", systemSymbol: "info.circle") {
            AboutPanel.present()
        }
        let quit = ClosureMenuItem(title: "Quit Runway", systemSymbol: "power", keyEquivalent: "q") {
            NSApplication.shared.terminate(nil)
        }

        return [
            customize,
            settings,
            memory,
            .separator(),
            makeShareScreenshotMenuItem(),
            updates,
            .separator(),
            reportIssue,
            about,
            quit,
        ]
    }

    /// Share Screenshot submenu listing each visible dashboard provider, evaluated only on menu open.
    private func makeShareScreenshotMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let groups = layout.dashboardGroups(dataStore: dataStore)
        if groups.isEmpty {
            let empty = NSMenuItem(title: "No Enabled Providers", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for group in groups {
                let item = ClosureMenuItem(title: container.displayName(for: group.provider)) {
                    shareCard(group)
                }
                submenu.addItem(item)
            }
        }
        let parent = NSMenuItem(title: "Share Screenshot", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        parent.submenu = submenu
        return parent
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
