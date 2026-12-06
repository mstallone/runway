import SwiftUI

/// True in readable party mode so leaf views (meter bars, provider marks) apply party styling.
/// Defaults to `false` so ShareCard exports and standard surfaces stay unaffected.
private struct PopoverPartyModeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var popoverPartyMode: Bool {
        get { self[PopoverPartyModeKey.self] }
        set { self[PopoverPartyModeKey.self] = newValue }
    }
}

/// Whether the hosting popover is currently on-screen (seeded from `PopoverTransparencyStore.popoverShown`).
/// Defaults to `false` so windowless hosts like ShareCard never mount animation loops.
private struct PopoverIsVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var popoverIsVisible: Bool {
        get { self[PopoverIsVisibleKey.self] }
        set { self[PopoverIsVisibleKey.self] = newValue }
    }

    /// Monotonic close counter seeded from `PopoverTransparencyStore.popoverCloseCount`.
    /// Views that only clear transient hover/expansion state on close observe this instead of
    /// `popoverIsVisible` so opening the popover does not re-evaluate them.
    var popoverCloseCount: UInt64 {
        get { self[PopoverCloseCountKey.self] }
        set { self[PopoverCloseCountKey.self] = newValue }
    }
}

private struct PopoverCloseCountKey: EnvironmentKey {
    static let defaultValue: UInt64 = 0
}

/// Drives `content(t)` with a live `TimelineView(.animation)` while visible and a static frame when
/// hidden (`t` is `timeIntervalSinceReferenceDate`). Uses structural `if shown` mounting (with
/// `.transition(.identity)` on both branches so toggles crossfade) so the timeline fully unmounts
/// when hidden and attaches immediately on in-place activation; do not replace with
/// `TimelineView(.animation(paused:))`, which stalls on in-place flips and stays mounted.
struct VisibilityGatedTimeline<Content: View>: View {
    @Environment(\.popoverIsVisible) private var shown
    private let content: (TimeInterval) -> Content

    init(@ViewBuilder content: @escaping (TimeInterval) -> Content) {
        self.content = content
    }

    var body: some View {
        if shown {
            TimelineView(.animation) { timeline in
                content(timeline.date.timeIntervalSinceReferenceDate)
            }
            .transition(.identity)
        } else {
            content(Date().timeIntervalSinceReferenceDate)
                .transition(.identity)
        }
    }
}

enum PartyMode {
    /// Vivid gradient fill for meter bars in party mode. The bar still shows its fraction by width, so
    /// it stays readable — it just trades the solid severity color for party colors.
    static let meterFill = AnyShapeStyle(
        LinearGradient(
            colors: [
                Color(red: 1.00, green: 0.35, blue: 0.78),
                Color(red: 0.60, green: 0.42, blue: 1.00),
                Color(red: 0.30, green: 0.85, blue: 1.00),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    )
}

extension View {
    /// A gentle pulse + color shimmer for the provider marks while party mode is on; identity otherwise
    /// (no `TimelineView` mounted when the party is off).
    @ViewBuilder
    func partyPulse(_ active: Bool) -> some View {
        if active {
            modifier(PartyPulseModifier())
        } else {
            self
        }
    }
}

private struct PartyPulseModifier: ViewModifier {
    func body(content: Content) -> some View {
        VisibilityGatedTimeline { t in pulse(content, at: t) }
    }

    private func pulse(_ content: Content, at t: TimeInterval) -> some View {
        content
            .scaleEffect(1 + sin(t * 3.2) * 0.12)
            .hueRotation(.degrees(sin(t * 2.0) * 28))
    }
}
