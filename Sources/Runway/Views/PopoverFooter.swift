import SwiftUI

/// Fixed-height dashboard footer bar: app identity, next-update countdown, gear options menu, and
/// transient share/pin notices. Keyed on the page's `screen` so each page retains its own footer
/// during screen switches. Mounted as a safe-area bar (`pinnedFooter`) so its position tracks the
/// animated panel frame edge on every morph frame.
struct PopoverFooter: View {
    let screen: PopoverScreen
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    let horizontalPadding: CGFloat
    /// The bar's fixed height — `DashboardView.footerHeight`, the same constant the height
    /// coordinator sums into each screen's morph target.
    let height: CGFloat

    @Environment(\.popoverIsVisible) private var popoverIsVisible

    @State private var isRefreshHovered = false

    @ViewBuilder
    var body: some View {
        if screen == .dashboard {
            HStack(alignment: .center, spacing: 10) {
                footerIdentity
                Spacer(minLength: 8)
                nextUpdateButton
                HeaderView()
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .modifier(FooterSurface())
            .overlay(alignment: .top) {
                if layout.shareConfirmation {
                    shareCopiedPill
                        .offset(y: -34)
                }
            }
            .animation(Motion.spring, value: layout.shareConfirmation)
            .animation(Motion.spring, value: layout.shareConfirmationTrigger)
        }
    }

    private var shareCopiedPill: some View {
        TransientPill(
            systemImage: "checkmark.circle.fill",
            text: "Copied to clipboard",
            tint: Theme.positive,
            trigger: layout.shareConfirmationTrigger
        )
    }

    /// The leading identity line — the app version, swapped for the transient pin-limit notice while
    /// one is showing.
    private var footerIdentity: some View {
        Group {
            if let notice = layout.pinLimitNotice {
                Text(notice)
                    .foregroundStyle(Theme.notice)
                    .denyShake(trigger: layout.pinNoticeShakeTrigger, shakeOnAppear: true)
            } else {
                Text("Runway \(AppInfo.version)")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .animation(Motion.spring, value: layout.pinLimitNotice)
    }

    /// The compact countdown — a small refresh glyph plus "3m" / "45s" until the next update, swapped
    /// for a mini spinner while a refresh is in flight. Clicking it (or ⌘R) refreshes immediately.
    private var nextUpdateButton: some View {
        Button {
            refreshNow()
        } label: {
            updateStatusLabel
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("r", modifiers: .command)
        .hoverTooltip("Refresh now (⌘R)")
        .disabled(isUpdating)
        .onHover { isRefreshHovered = $0 }
        // `NSPanel.orderOut` retains this SwiftUI tree and may not deliver a hover exit, so clear the
        // hover at the panel's authoritative close signal.
        .onChange(of: popoverIsVisible) { _, isVisible in
            if !isVisible { isRefreshHovered = false }
        }
        // The footer view itself stays mounted across screen switches while this button is
        // conditionally removed (Customize empties the body), and a removed view gets no hover
        // exit — reset here so the button can't remount pre-highlighted.
        .onDisappear { isRefreshHovered = false }
    }

    private var updateStatusLabel: some View {
        HStack(spacing: 4) {
            if isUpdating {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 9, weight: .semibold))
                FooterCountdownText(lastRefreshAt: dataStore.lastRefreshAt)
            }
        }
        .font(.caption2)
        .foregroundStyle(isRefreshHovered && !isUpdating ? .primary : .secondary)
        .animation(.easeOut(duration: 0.12), value: isRefreshHovered)
    }

    private var isUpdating: Bool {
        dataStore.isPreparingInteractiveRefresh || !dataStore.refreshingProviderIDs.isEmpty
    }

    private func refreshNow() {
        guard !isUpdating else { return }
        Task { await dataStore.refreshAll(force: true, interactive: true) }
    }
}

/// Leaf countdown text observing `DashboardClock.perSecond` in isolation so 1-second ticks while
/// the popover is open never re-evaluate the rest of `PopoverFooter` or `HeaderView`.
private struct FooterCountdownText: View {
    let lastRefreshAt: Date?
    @Environment(DashboardClock.self) private var clock: DashboardClock?

    var body: some View {
        // Reserve a slot for the widest value ("59s") so a tick that drops a digit can't nudge
        // the glyph or gear sideways.
        ZStack(alignment: .leading) {
            Text("59s")
                .monospacedDigit()
                .hidden()
            Text(Self.countdownText(lastRefreshAt: lastRefreshAt, now: clock?.perSecond ?? Date()))
                .monospacedDigit()
        }
    }

    static func countdownText(lastRefreshAt: Date?, now: Date) -> String {
        let base = lastRefreshAt ?? now
        let remaining = max(0, base.addingTimeInterval(RefreshSetting.interval).timeIntervalSince(now))
        let totalSeconds = Int(remaining.rounded(.up))
        if totalSeconds >= 60 {
            let minutes = Int((Double(totalSeconds) / 60).rounded(.up))
            return "\(minutes)m"
        }
        return "\(totalSeconds)s"
    }
}

/// The footer sits on the page surface like the dashboard's sections, not on a bar of its own. On
/// macOS 26+ the soft bottom scroll edge fades content as it passes beneath, so the footer draws
/// nothing. macOS 15 has no such fade, so the footer paints the page surface (frosted under the
/// translucent treatment) to keep scrolled content out from under its text.
private struct FooterSurface: ViewModifier {
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
        } else {
            content.background {
                switch treatment {
                case .opaque: Theme.traySurface
                case .translucent: Rectangle().fill(.regularMaterial)
                }
            }
        }
    }
}
