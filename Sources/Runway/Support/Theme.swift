import SwiftUI
import AppKit

/// Central adaptive color palette and card surface styles.
/// Cards sit on an opaque tray by default (`cardOutline` on the dashboard, `cardSurface` for
/// settings and lifted drag previews) and adopt `.regularMaterial` under translucent treatments.
enum Theme {
    /// Hierarchical secondary tint for the provider marks.
    static let iconGray = AnyShapeStyle(.secondary)

    /// Meter fill for a severity band — the macOS system palette (the battery-style traffic light),
    /// never hand-tuned hexes, so the bars track light/dark and accessibility settings like every
    /// other system meter. Full strength: on the opaque surface there's no glass to temper against.
    static func meterFill(_ severity: WidgetData.MeterSeverity) -> AnyShapeStyle {
        AnyShapeStyle(meterColor(severity))
    }

    private static func meterColor(_ severity: WidgetData.MeterSeverity) -> Color {
        switch severity {
        case .normal: return Color(nsColor: .systemBlue)
        case .warning: return Color(nsColor: .systemYellow)
        case .critical: return Color(nsColor: .systemRed)
        }
    }

    /// Inline notice/alert tint (refresh warning triangle, pin-limit notice, settings errors) — the
    /// system orange at full strength, matching the meter fills.
    static let notice = AnyShapeStyle(Color(nsColor: .systemOrange))

    /// Inline success tint (the "screenshot copied to clipboard" confirmation) — the system green at
    /// full strength, the positive counterpart to `notice`'s orange.
    static let positive = AnyShapeStyle(Color(nsColor: .systemGreen))

    // MARK: - Surfaces

    /// Opaque popover backdrop (`textBackgroundColor`), shared by `StatusItemController` and SwiftUI.
    static let trayNSColor: NSColor = .textBackgroundColor
    static var traySurface: Color { Color(nsColor: trayNSColor) }

    /// Adaptive grouped-card fill (`.fill.quaternary`) composited over the card base.
    static let cardFill = AnyShapeStyle(.fill.quaternary)

    /// The single corner radius for every metric/settings card surface and its lifted twin, so the
    /// floating drag preview always matches the live card's shape.
    static let cardCornerRadius: CGFloat = 12

    /// How far an unavailable account recedes: its mark, its name, and its one line, the way the
    /// menu bar fades an exhausted account's icon.
    static let unavailableOpacity: Double = 0.45

    /// The rounded rectangle shared by every card surface (live and lifted), so the shape is defined once.
    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
    }
}

extension View {
    /// Borderless grouped-card surface (`traySurface` + `cardFill` when opaque; `.regularMaterial` +
    /// `cardFill` when translucent). Drawing the base keeps lifted drag previews solid while floating.
    func cardSurface() -> some View {
        modifier(CardSurfaceModifier())
    }

    /// Hairline-outlined dashboard section surface, backed by `.regularMaterial` when translucent.
    func cardOutline() -> some View {
        modifier(CardOutlineModifier())
    }

    /// A single-row lifted preview surface: the card surface plus a thin separator hairline that fences
    /// a free-floating one-row chip off from the rows beneath it (the multi-row provider previews don't
    /// take the hairline — their shadow alone reads as detached).
    func liftedRowSurface() -> some View {
        cardSurface()
            .overlay { Theme.cardShape.strokeBorder(.separator, lineWidth: 0.5) }
    }

    /// The trailing on/off switch styling shared by every settings + Customize row toggle: no inline
    /// label (the row's leading text is the label), the native switch style, small control size.
    func settingsSwitchStyle() -> some View {
        labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

private struct CardSurfaceModifier: ViewModifier {
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        content.background {
            switch treatment {
            case .opaque:
                Theme.cardShape
                    .fill(Theme.traySurface)
                    .overlay { Theme.cardShape.fill(Theme.cardFill) }
            case .translucent:
                // Standard `.regularMaterial` (not `glassEffect`) keeps content cards legible over
                // translucent backdrops while reserving Liquid Glass for chrome.
                Theme.cardShape
                    .fill(.regularMaterial)
                    .overlay { Theme.cardShape.fill(Theme.cardFill) }
            }
        }
    }
}

/// Backs `cardOutline`.
private struct CardOutlineModifier: ViewModifier {
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        content.background {
            if treatment == .translucent {
                Theme.cardShape.fill(.regularMaterial)
            }
            Theme.cardShape.strokeBorder(.separator, lineWidth: 1)
        }
    }
}
