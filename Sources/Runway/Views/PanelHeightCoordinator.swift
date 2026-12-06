import CoreGraphics
import Observation

/// Computes each popover screen's ideal height from measured scroll content plus fixed chrome
/// heights, clamped to the panel's allowed range. Held as `@State` by `DashboardView`, which observes
/// `measuredIdeal` to drive panel height animations.
@MainActor
@Observable
final class PanelHeightCoordinator {
    /// The panel height each screen wants (top bar + footer + scroll content) — the morph target the
    /// view animates toward. `private(set)`: written only through the measurement setter below.
    private(set) var measuredIdeal: [PopoverScreen: CGFloat] = [:]

    @ObservationIgnored private var measuredScrollContent: [PopoverScreen: CGFloat] = [:]
    @ObservationIgnored private let topBarHeight: CGFloat
    @ObservationIgnored private let footerHeight: CGFloat

    init(topBarHeight: CGFloat, footerHeight: CGFloat) {
        self.topBarHeight = topBarHeight
        self.footerHeight = footerHeight
    }

    /// Record a screen's measured scroll-content height (from the view's geometry action) and recompose
    /// its ideal.
    func setScrollContent(_ height: CGFloat, for screen: PopoverScreen) {
        measuredScrollContent[screen] = height
        recomposeIdeal(for: screen)
    }

    /// Sum a screen's measured content and fixed chrome into its ideal panel height. The dashboard
    /// shows no top bar; Customize shows no footer. A zero/absent scroll content leaves the ideal unset
    /// (not yet measured), so the view keeps the controller's opening guess until a real measurement
    /// lands.
    private func recomposeIdeal(for screen: PopoverScreen) {
        guard let content = measuredScrollContent[screen], content > 0 else { return }
        let topBar: CGFloat = screen == .dashboard ? 0 : topBarHeight
        let footer: CGFloat = screen == .customize ? 0 : footerHeight
        measuredIdeal[screen] = topBar + footer + content
    }

    /// The clamped target height for a screen, or `nil` until it's been measured.
    func target(for screen: PopoverScreen) -> CGFloat? {
        measuredIdeal[screen].map(clamped)
    }

    /// Clamp an ideal to the panel's [min, screen-max] via the shared hook (identity when unset).
    private func clamped(_ ideal: CGFloat) -> CGFloat {
        MenuBarPopover.clampHeight?(ideal) ?? ideal
    }
}
