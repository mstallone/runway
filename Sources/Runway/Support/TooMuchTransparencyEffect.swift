import SwiftUI

extension View {
    /// Applies the party or drunk transparency easter-egg layers under one stable modifier so mode
    /// transitions crossfade over 0.55s.
    func tooMuchTransparency(_ style: PopoverTransparencyStyle) -> some View {
        modifier(TooMuchTransparencyModifier(style: style))
    }
}

/// Shared party palette — a cocktail of hot pink, violet, teal, and amber.
private let partyColors: [Color] = [
    Color(red: 1.00, green: 0.32, blue: 0.74),
    Color(red: 0.62, green: 0.40, blue: 1.00),
    Color(red: 0.30, green: 0.85, blue: 0.95),
    Color(red: 1.00, green: 0.72, blue: 0.30),
    Color(red: 1.00, green: 0.32, blue: 0.74),
]

/// One stable modifier whose layers come and go by `style`. The `.animation(value:)` plus per-layer
/// `.transition(.opacity)` is what makes toggling the egg fade in and out (the AppKit window alpha and
/// backdrop crossfade on the same ~0.55s ease, driven by `StatusItemController`).
private struct TooMuchTransparencyModifier: ViewModifier {
    let style: PopoverTransparencyStyle

    private var isParty: Bool { style == .party }
    private var isDrunk: Bool { style == .drunk }

    func body(content: Content) -> some View {
        content
            .modifier(DrunkDistortion(active: isDrunk))
            .background {
                if isParty { PartyBackdrop().transition(.opacity) }
            }
            .overlay {
                if isParty { PartyRim().transition(.opacity).allowsHitTesting(false) }
            }
            .overlay {
                if isDrunk { DrunkOverlays().transition(.opacity).allowsHitTesting(false) }
            }
            .environment(\.popoverPartyMode, isParty)
            .animation(.easeInOut(duration: 0.55), value: style)
    }
}

// MARK: - Party (loud but readable)

/// Animated gradient tint behind frosted party cards. Uses alpha opacity rather than a SwiftUI
/// blend mode so the AppKit behind-window vibrancy backdrop blends through.
private struct PartyBackdrop: View {
    var body: some View {
        VisibilityGatedTimeline { t in gradient(at: t) }
    }

    private func gradient(at t: TimeInterval) -> some View {
        ZStack {
            AngularGradient(colors: partyColors, center: .center, angle: .degrees(t * 28))
                .opacity(0.5)   // translucent tint, so the blurred desktop blends through the colors
            RadialGradient(
                colors: [Color.white.opacity(0.15), .clear],
                center: UnitPoint(x: 0.5 + cos(t * 0.5) * 0.3, y: 0.5 + sin(t * 0.6) * 0.3),
                startRadius: 0,
                endRadius: 240
            )
            .blendMode(.plusLighter)
        }
    }
}

/// A glowing rim that rotates around the popover edge — pure party, never over the text.
private struct PartyRim: View {
    var body: some View {
        VisibilityGatedTimeline { t in rim(at: t) }
    }

    private func rim(at t: TimeInterval) -> some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .strokeBorder(
                AngularGradient(colors: partyColors, center: .center, angle: .degrees(-t * 36)),
                lineWidth: 2.5
            )
            .shadow(color: Color(red: 1, green: 0.4, blue: 0.85).opacity(0.7), radius: 7)
    }
}

// MARK: - Drunk (the woozy, barely-readable escalation)

/// Applies blur, hue wobble, and sway while Drunk Mode is active; identity when inactive.
/// Uses `VisibilityGatedTimeline`'s structural `if shown` mount so hidden popovers fully unmount the
/// animation timeline while keeping a static blurred frame instead of snapping off on close.
private struct DrunkDistortion: ViewModifier {
    let active: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if active {
            VisibilityGatedTimeline { t in distort(content, at: t) }
        } else {
            content
        }
    }

    private func distort(_ content: Content, at t: TimeInterval) -> some View {
        content
            .saturation(1.55)
            .blur(radius: 3.6)
            .hueRotation(.degrees(sin(t * 1.1) * 16))
            .scaleEffect(1.05 * (1 + sin(t * 1.2) * 0.018))   // over-scale hides sway gaps
            .rotationEffect(.degrees(sin(t * 1.5) * 1.1))     // the room is spinning
    }
}

/// Translucent glass lens and rotating pink wash layered over content in Drunk Mode.
private struct DrunkOverlays: View {
    var body: some View {
        VisibilityGatedTimeline { t in haze(at: t) }
    }

    private func haze(at t: TimeInterval) -> some View {
        ZStack {
            glassLens()
            AngularGradient(colors: partyColors, center: .center, angle: .degrees(t * 26))
                .opacity(0.5)
        }
    }

    @ViewBuilder
    private func glassLens() -> some View {
        if #available(macOS 26, *) {
            Color.clear.glassEffect(.clear, in: Rectangle())
        } else {
            Rectangle().fill(.ultraThinMaterial)
        }
    }
}
