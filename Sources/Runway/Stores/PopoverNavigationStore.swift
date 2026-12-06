import Observation

/// Active screen inside the menu-bar popover. Settings lives in `SettingsWindowController`.
enum PopoverScreen: Hashable, Sendable {
    case dashboard
    case customize

    /// Horizontal order for screen transitions (higher rank enters from the trailing edge).
    var slideRank: Int {
        switch self {
        case .dashboard: 0
        case .customize: 1
        }
    }
}

/// In-popover screen routing, Customize master/detail state, and slide transition bookkeeping.
@MainActor
@Observable
final class PopoverNavigationStore {
    var screen = PopoverScreen.dashboard {
        didSet {
            guard screen != oldValue else { return }
            // Update synchronously so the next render slides from the outgoing screen without a flash.
            screenSlideFrom = oldValue
            screenSlideID += 1
            // Reset Customize detail selection when leaving Customize or closing the popover.
            if screen != .customize { customizeProviderID = nil }
        }
    }
    /// Outgoing screen and monotonic counter driving horizontal transitions (not persisted).
    private(set) var screenSlideFrom = PopoverScreen.dashboard
    private(set) var screenSlideID = 0
    /// Selected provider ID for the Customize detail view (`nil` shows the provider list; not persisted).
    var customizeProviderID: String?
}
