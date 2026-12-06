import CoreGraphics

/// Discrete popover transparency level resolved from user settings, easter-egg state, and
/// macOS accessibility flags.
enum PopoverTransparencyStyle: Equatable, Sendable {
    /// Solid, opaque panel.
    case opaque
    /// Increase Transparency: behind-window system vibrancy with legible text.
    case increased
    /// Party Mode: translucent backdrop tinted by an animated gradient with frosted cards.
    case party
    /// Party + Drunk Mode: faded, blurred, swaying panel.
    case drunk

    /// How the page tray and cards paint their base.
    var surfaceTreatment: PopoverSurfaceTreatment {
        switch self {
        case .opaque: return .opaque
        // All three translucent modes clear the page so the behind-window vibrancy backdrop (the
        // blurred desktop) shows through; party tints that same backdrop rather than replacing it.
        case .increased, .party, .drunk: return .translucent
        }
    }

    /// Window-level alpha. Opaque, increased, and party keep full window opacity (relying on the
    /// translucent backdrop so text stays crisp); only drunk fades the whole window.
    var windowAlpha: CGFloat {
        switch self {
        case .opaque, .increased, .party: return 1
        case .drunk: return 0.62
        }
    }

    /// The window shadow reads as a hard rectangle once the surface is a faint haze, so drop it there.
    var wantsShadow: Bool {
        switch self {
        case .opaque, .increased, .party: return true
        case .drunk: return false
        }
    }

    /// Whether Liquid Glass controls need an adaptive material backing over translucent surfaces.
    var needsChromeLegibilityBacking: Bool {
        switch self {
        case .increased, .party: return true
        case .opaque, .drunk: return false
        }
    }

    /// Resolves effective style: Reduce Transparency / Increase Contrast always clamp to `.opaque`,
    /// followed by secret-code modes, then `increaseTransparency`, then `.opaque`.
    static func resolve(
        increaseTransparency: Bool,
        secretCodeActive: Bool,
        drunkMode: Bool,
        reduceTransparency: Bool,
        increaseContrast: Bool
    ) -> PopoverTransparencyStyle {
        // Accessibility wins over every translucent treatment, the egg included.
        if reduceTransparency || increaseContrast {
            return .opaque
        }
        if secretCodeActive {
            return drunkMode ? .drunk : .party
        }
        if increaseTransparency {
            return .increased
        }
        return .opaque
    }
}
