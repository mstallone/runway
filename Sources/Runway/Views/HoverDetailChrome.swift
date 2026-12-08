import AppKit
import SwiftUI

/// A compact structured Tier 1 tooltip for multi-part hints (optional title, left-aligned lines,
/// optional muted footnote).
struct StructuredTooltip: Equatable {
    let title: String?
    let lines: [String]
    let footnote: String?

    init(title: String? = nil, lines: [String], footnote: String? = nil) {
        self.title = title
        self.lines = lines
        self.footnote = footnote
    }

    var accessibilityHint: String {
        ([title].compactMap { $0 } + lines + [footnote].compactMap { $0 }).joined(separator: ". ")
    }
}

/// Shared layout constants for every floating inspect card (`TileDetailView`, `RateLimitResetsDetail`,
/// `ModelUsageDetail`, `UsageTrendDetail`) so all four surfaces read as one family.
enum HoverDetailMetrics {
    static let cornerRadius: CGFloat = 10
    static let horizontalPadding: CGFloat = 10
    static let verticalPadding: CGFloat = 8
    static let sectionSpacing: CGFloat = 6
    static let anchorGap: CGFloat = 5
    /// One physical Retina pixel (`0.5pt`) — crisp specular rim matching native macOS floating panels.
    static let borderWidth: CGFloat = 0.5
}

/// Shared floating card shell matching Runway's surface treatment with native macOS elevation:
/// pure white in Light mode, gently lifted dark surface (`windowBackgroundColor`) in Dark mode so the
/// card separates cleanly from the `#1E1E1E` tray beneath it, and a real behind-window vibrancy
/// backdrop when translucent, framed by a whisper-thin `0.5pt` adaptive rim.
struct HoverCardSurface<Content: View>: View {
    @Environment(\.popoverSurfaceTreatment) private var treatment
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HoverDetailMetrics.cornerRadius, style: .continuous)
        content()
            .background {
                FloatingSurfaceFill(
                    cornerRadius: HoverDetailMetrics.cornerRadius,
                    treatment: treatment,
                    colorScheme: colorScheme
                )
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    FloatingSurfaceRim.color(for: colorScheme),
                    lineWidth: HoverDetailMetrics.borderWidth
                )
            }
    }
}

/// Adaptive 0.5pt rim for floating surfaces: subtle specular highlight in Dark mode, whisper-thin
/// hairline in Light mode so the native window shadow carries the elevation.
enum FloatingSurfaceRim {
    static func color(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.13) : Color.black.opacity(0.09)
    }
}

/// Fill backing every floating surface (inspect cards and tooltips). Uses a real behind-window
/// `NSVisualEffectView` in translucent mode because SwiftUI `.regularMaterial` cannot sample behind
/// a standalone `NSPanel`.
struct FloatingSurfaceFill: View {
    let cornerRadius: CGFloat
    let treatment: PopoverSurfaceTreatment
    let colorScheme: ColorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        switch treatment {
        case .opaque:
            // In Dark mode, `windowBackgroundColor` lifts gently above `Theme.traySurface`
            // (`textBackgroundColor`) so floating cards read as elevated without needing a heavy border.
            // In Light mode, `Theme.traySurface` stays crisp pure white.
            shape.fill(colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Theme.traySurface)
        case .translucent:
            BehindWindowPopoverMaterial(cornerRadius: cornerRadius)
        }
    }
}

/// Behind-window macOS popover vibrancy (`NSVisualEffectView`) with a cached stretchable rounded
/// mask so translucent floating cards match `PopoverBackdropView` with zero per-frame allocations.
private struct BehindWindowPopoverMaterial: NSViewRepresentable {
    let cornerRadius: CGFloat

    @MainActor private static var maskCache: [CGFloat: NSImage] = [:]

    final class Coordinator {
        var lastCornerRadius: CGFloat?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.maskImage = Self.cachedMaskImage(cornerRadius: cornerRadius)
        context.coordinator.lastCornerRadius = cornerRadius
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        guard context.coordinator.lastCornerRadius != cornerRadius else { return }
        nsView.maskImage = Self.cachedMaskImage(cornerRadius: cornerRadius)
        context.coordinator.lastCornerRadius = cornerRadius
    }

    @MainActor
    private static func cachedMaskImage(cornerRadius: CGFloat) -> NSImage {
        if let cached = maskCache[cornerRadius] { return cached }
        let side = cornerRadius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius, left: cornerRadius,
            bottom: cornerRadius, right: cornerRadius
        )
        image.resizingMode = .stretch
        maskCache[cornerRadius] = image
        return image
    }
}

/// Feather-light hairline separator between header, body, and footer zones inside an inspect card.
struct HoverDetailDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 0.5)
    }
}

/// Consistent top bar for every inspect card: semibold title, optional compact subtitle, and an optional
/// trailing summary/status view so the user always knows what the card is detailing at a glance.
struct HoverDetailHeader<Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            trailing()
        }
    }
}

/// Quiet left-aligned source/provenance footer shared by inspect cards, separated by a subtle hairline.
struct HoverDetailFooter: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HoverDetailDivider()
            Text(text)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Compact severity indicator + label used in inspect-card headers (e.g. `• On Pace`, `🔥 Burning Fast`).
/// Uses a colored dot (or SF Symbol such as `flame.fill`) with high-contrast secondary text so
/// yellow stays legible in both Light and Dark appearances.
struct HoverStatusBadge: View {
    let label: String
    var severity: WidgetData.MeterSeverity?
    var symbol: String?

    var body: some View {
        HStack(spacing: symbol == nil ? 4 : 3) {
            if let symbol, let severity {
                Image(systemName: symbol)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.meterFill(severity))
                    .accessibilityHidden(true)
            } else if let severity {
                Circle()
                    .fill(Theme.meterFill(severity))
                    .frame(width: 5.5, height: 5.5)
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// Compact Tier 1 tooltip bubble: single-line hints stay centered; multi-line or wrapped text
/// left-aligns so paragraphs never look ragged. Uses the shared floating surface & 0.5pt rim.
struct TooltipBubble: View {
    let text: String
    /// When set, the text wraps to this width (long tooltips); `nil` keeps it a snug single line.
    let maxTextWidth: CGFloat?

    @Environment(\.popoverSurfaceTreatment) private var treatment
    @Environment(\.colorScheme) private var colorScheme

    /// Inner horizontal padding around the text. `TooltipPresenter` subtracts it when deriving the
    /// text wrap width from the bubble's max width.
    static let horizontalPadding: CGFloat = 9

    private var isMultiLine: Bool {
        maxTextWidth != nil || text.contains("\n")
    }

    var body: some View {
        let radius: CGFloat = 7
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        label
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, isMultiLine ? 6 : 4)
            .background {
                FloatingSurfaceFill(cornerRadius: radius, treatment: treatment, colorScheme: colorScheme)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    FloatingSurfaceRim.color(for: colorScheme),
                    lineWidth: HoverDetailMetrics.borderWidth
                )
            }
    }

    @ViewBuilder
    private var label: some View {
        let alignment: TextAlignment = isMultiLine ? .leading : .center
        let frameAlignment: Alignment = isMultiLine ? .leading : .center
        let content = Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .multilineTextAlignment(alignment)
        if let maxTextWidth {
            content.frame(width: maxTextWidth, alignment: frameAlignment)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            content.fixedSize()
        }
    }
}

/// Structured Tier 1 tooltip for multi-part hints (title + left-aligned lines + optional muted
/// footnote), using the shared floating surface & 0.5pt rim.
struct StructuredTooltipBubble: View {
    let tooltip: StructuredTooltip

    @Environment(\.popoverSurfaceTreatment) private var treatment
    @Environment(\.colorScheme) private var colorScheme

    private static let maxContentWidth: CGFloat = 240

    var body: some View {
        let radius: CGFloat = 9
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            if let title = tooltip.title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            if !tooltip.lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(tooltip.lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let footnote = tooltip.footnote, !footnote.isEmpty {
                Text(footnote)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: Self.maxContentWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            FloatingSurfaceFill(cornerRadius: radius, treatment: treatment, colorScheme: colorScheme)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                FloatingSurfaceRim.color(for: colorScheme),
                lineWidth: HoverDetailMetrics.borderWidth
            )
        }
    }
}
