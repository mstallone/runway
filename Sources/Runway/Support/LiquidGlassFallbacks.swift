import SwiftUI

/// Availability-gated wrappers for macOS 26 (Tahoe) Liquid Glass APIs with cosmetic macOS 15
/// (Sequoia) fallbacks. Centralizes `#available(macOS 26, *)` checks so views stay branch-free.
extension View {
    /// Liquid Glass button style on macOS 26, the matching bordered style on macOS 15.
    ///
    /// `.glass`/`.glassProminent` and `.bordered`/`.borderedProminent` are distinct
    /// `PrimitiveButtonStyle` types, so this branches the whole `.buttonStyle(...)` call through a
    /// `@ViewBuilder` rather than a ternary (which would not type-check).
    @ViewBuilder
    func glassButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else {
            if prominent {
                buttonStyle(.borderedProminent)
            } else {
                buttonStyle(.bordered)
            }
        }
    }

    /// Interactive Liquid Glass surface behind a `.buttonStyle(.plain)` container on macOS 26+,
    /// or frosted material with a hairline border on macOS 15. Set `reinforced` over translucent
    /// backdrops to add a frosted backing beneath the glass for legibility.
    @ViewBuilder
    func interactiveGlass(in shape: some InsettableShape, reinforced: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if reinforced {
                background(.regularMaterial, in: shape)
                    .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
                    .glassEffect(.regular.interactive(), in: shape)
            } else {
                glassEffect(.regular.interactive(), in: shape)
            }
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        }
    }

    /// Content-aware Liquid Glass chrome bar on macOS 26+, or `.bar` material on macOS 15.
    @ViewBuilder
    func barGlass() -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: Rectangle())
        } else {
            background(.bar)
        }
    }

    /// Pins a bottom bar below scrolling content. On macOS 26 this uses `safeAreaBar`, which also
    /// feeds the native scroll-edge blur as content passes under it; on macOS 15 it uses
    /// `safeAreaInset` (macOS 12+), which pins the bar identically but without the blur.
    @ViewBuilder
    func pinnedFooter<Footer: View>(spacing: CGFloat, @ViewBuilder content: () -> Footer) -> some View {
        if #available(macOS 26, *) {
            safeAreaBar(edge: .bottom, spacing: spacing, content: content)
        } else {
            safeAreaInset(edge: .bottom, spacing: spacing, content: content)
        }
    }

    /// Pins a bar above scrolling content (the Customize / Settings back nav bar). On macOS 26 this
    /// uses `safeAreaBar`, which also feeds the native scroll-edge blur as content passes under it; on
    /// macOS 15 it uses `safeAreaInset` (macOS 12+), which pins the bar identically but without the blur.
    @ViewBuilder
    func pinnedTopBar<Bar: View>(spacing: CGFloat, @ViewBuilder content: () -> Bar) -> some View {
        if #available(macOS 26, *) {
            safeAreaBar(edge: .top, spacing: spacing, content: content)
        } else {
            safeAreaInset(edge: .top, spacing: spacing, content: content)
        }
    }

    /// Applies the soft top scroll-edge effect on macOS 26. On macOS 15 there is no equivalent, so
    /// this is a no-op — the scroll view still scrolls and clips correctly, it just loses the blur.
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    /// Liquid Glass surface for an in-panel modal alert card (`PopoverModalOverlay`) on macOS 26+,
    /// or a frosted material card with a hairline separator on macOS 15. Uses the Tahoe continuous
    /// corner radius (22pt) on macOS 26+ so capsule action buttons sit concentrically inside it, and
    /// 14pt on macOS 15. Kept in `.background` so child controls (`ModalTextField` and `.glass`
    /// action buttons) never sit inside a parent glass refraction layer.
    @ViewBuilder
    func modalAlertCard() -> some View {
        if #available(macOS 26, *) {
            let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
            background {
                shape
                    .fill(Theme.traySurface.opacity(0.84))
                    .glassEffect(.regular, in: shape)
            }
            .shadow(color: .black.opacity(0.22), radius: 20, y: 8)
        } else {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
        }
    }

    /// Soft bottom scroll-edge fade under the pinned footer on macOS 26+; no-op on macOS 15.
    @ViewBuilder
    func softBottomScrollEdge() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self
        }
    }
}
