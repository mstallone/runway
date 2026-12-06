import AppKit
import SwiftUI

/// Shared motion curves that collapse to a short travel-free ease under Reduce Motion.
/// Read per animation start so system preference changes apply without a restart.
enum Motion {
    static var spring: Animation {
        reduceMotion ? reducedMotionFallback : .spring(response: 0.42, dampingFraction: 0.80)
    }

    static var modeSwitch: Animation {
        reduceMotion ? reducedMotionFallback : .easeInOut(duration: 0.18)
    }

    /// The dashboard↔Customize screen push (`DashboardView`): full-panel-width travel plus the
    /// co-animated height morph. Critically damped, unlike `spring`: at 320pt of travel the default
    /// spring's ~1–2% overshoot swings the whole page several points past its rest position —
    /// exposing a strip of bare tray at the panel edge — and bounces the panel's bottom edge along
    /// with it, which reads as jank rather than liveliness.
    static var push: Animation {
        reduceMotion ? reducedMotionFallback : .spring(response: 0.38, dampingFraction: 1.0)
    }

    /// Reduced-motion-aware stand-in for ad-hoc `.snappy` animations in views.
    static var snappy: Animation {
        reduceMotion ? reducedMotionFallback : .snappy(duration: 0.25)
    }

    /// For effects that can't be expressed as a shorter curve (the deny shake's travel, decorative
    /// pulses): check this and skip the motion entirely.
    static var reduceMotionEnabled: Bool { reduceMotion }

    /// Fast enough that height/size changes read as an immediate replacement (no visible travel),
    /// while still letting SwiftUI coalesce the frame change cleanly.
    private static var reducedMotionFallback: Animation { .linear(duration: 0.05) }

    private static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

extension AnyTransition {
    /// A scale+fade entrance that collapses to an instant swap under Reduce Motion — scaling is
    /// exactly the kind of zoom the setting asks to avoid, and opacity transitions composite
    /// translucent material cards into transparency layers where they flash opaque (see
    /// `DashboardView.modeBody`), so the reduced form is `.identity`, not a fade.
    static func scaleOrInstant(scale: CGFloat, anchor: UnitPoint = .center) -> AnyTransition {
        Motion.reduceMotionEnabled
            ? .identity
            : .scale(scale: scale, anchor: anchor).combined(with: .opacity)
    }
}

extension View {
    /// Brief horizontal shake for denied actions; increment `trigger` to replay.
    /// Set `shakeOnAppear` only for labels inserted by the denial itself so persistent labels do
    /// not replay an earlier shake on remount.
    func denyShake(trigger: Int, shakeOnAppear: Bool = false) -> some View {
        modifier(DenyShakeModifier(trigger: trigger, shakeOnAppear: shakeOnAppear))
    }
}

/// Horizontal sine shake driven by an animatable phase (0→1 plays `shakes` full oscillations).
private struct DenyShakeEffect: GeometryEffect {
    var phase: CGFloat
    var travel: CGFloat = 5
    var shakes: CGFloat = 3

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(
            translationX: travel * sin(phase * .pi * shakes * 2),
            y: 0
        ))
    }
}

private struct DenyShakeModifier: ViewModifier {
    let trigger: Int
    let shakeOnAppear: Bool
    @State private var phase: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .modifier(DenyShakeEffect(phase: phase))
            .onChange(of: trigger) { shake() }
            .onAppear {
                if shakeOnAppear, trigger > 0 { shake() }
            }
    }

    private func shake() {
        // Skip under Reduce Motion; the accompanying notice label still conveys the denial.
        guard !Motion.reduceMotionEnabled else { return }
        // Restart from zero so back-to-back triggers each play a full shake.
        phase = 0
        withAnimation(.linear(duration: 0.4)) {
            phase = 1
        }
    }
}
