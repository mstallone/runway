import SwiftUI

/// Shared provider section header used by the dashboard and reorder previews: leading provider mark
/// and name, optional staleness tag or refresh spinner, trailing plan label, optional warning/connect
/// glyph (clickable to refresh when `onWarningRefresh` is provided), and optional expand chevron.
struct ProviderSectionHeader: View {
    let provider: Provider
    var plan: String?
    var warning: String?
    /// Whether `warning` is the neutral connect prompt (a credential exists but hasn't been loaded
    /// this process) rather than a problem. It swaps the amber triangle for a muted key glyph —
    /// same slot, same click-to-refresh behavior — so a state that needs no fixing doesn't wear a
    /// warning color.
    var noticeIsConnectPrompt: Bool = false
    /// Whether this provider's refresh is currently in flight — drives the small spinner beside the name
    /// so the section shows live feedback while values are being fetched (instead of silently sitting on
    /// the previous, possibly stale, numbers).
    var refreshing: Bool = false
    /// A muted "Outdated" hint shown only when the displayed snapshot has aged past its freshness window
    /// (dashboard only; `nil` in the reorder preview, which never surfaces staleness). Its tooltip carries
    /// the precise age.
    var staleness: StalenessHint?
    /// Forced refresh action when the notice glyph is clicked; `nil` renders an inert status glyph
    /// (used for reorder previews and non-refreshable notices).
    var onWarningRefresh: (() -> Void)?
    /// Set when this header names one account inside a grouped provider card (see
    /// `AccountCardGrouping`): the provider's mark and name sit once on the `ProviderFamilyHeader`
    /// above, so this header drops the mark, shows only the account's title in the quieter
    /// sub-header weight, and insets to the rows' edge. Everything else (plan, notices) is unchanged.
    var accountTitle: String?
    /// Whether the account's week is spent (see `AccountAvailability.isExhausted`): its mark and
    /// name fade, the way its icon does in the menu bar — both standalone and inside a grouped card,
    /// so unavailable accounts recede at a glance.
    var isUnavailable = false
    /// Whether this card's expanded section (On Demand metrics / quick links) is open (`true`),
    /// closed (`false`), or absent (`nil`, hides the chevron — also used for static drag previews).
    var isExpanded: Bool? = nil
    /// Optional expand toggle run when the trailing chevron is clicked.
    var onToggleExpand: (() -> Void)? = nil
    /// Reset credits hidden behind this card's On Demand section, if any. Drives the yellow (≤ 7d)
    /// or red (≤ 48h) dot left of the plan title while collapsed, plus its hover timeline popover.
    var onDemandResetCredits: OnDemandResetCredits? = nil

    /// Header type and icon use the same compact layout definition as the rows beneath them.
    private let density = DensitySetting.compact
    /// Margin kept around the provider mark inside its frame (a fraction of the frame). Subtracted
    /// from the header's leading padding so the mark's ink, not its frame, meets the leading edge.
    static let markInset: CGFloat = 0.04
    /// Fixed layout slot for the warning triangle (its natural width is ~12pt at this size).
    static let warningSlotWidth: CGFloat = 14
    /// Fixed layout slot for the trailing disclosure chevron.
    static let chevronSlotWidth: CGFloat = 10
    /// The click rectangle the notice glyph owns: a 10pt symbol is a poor target, so its button is
    /// this large while negative padding keeps its layout slot small.
    static let glyphHitSize: CGFloat = 28
    /// Spacing between the header row's items.
    static let itemSpacing: CGFloat = 5
    /// Cap height of the name's font, the vertical anchor for the header's glyphs.
    fileprivate nonisolated static let nameCapHeight: CGFloat = NSFont.systemFont(
        ofSize: DensitySetting.compact.headerPointSize,
        weight: .semibold
    ).capHeight
    /// Read for the live card name: a rename lands in the account registry and re-titles the header
    /// without a relaunch (the `Provider`'s own name is baked at launch).
    @Environment(AppContainer.self) private var container
    /// Party easter egg: pulse the provider mark. Off by default everywhere else.
    @Environment(\.popoverPartyMode) private var partyMode
    @Environment(\.popoverCloseCount) private var popoverCloseCount
    @Environment(\.codexResetClaim) private var codexResetClaim
    @Environment(DashboardClock.self) private var clock: DashboardClock?
    @State private var isHovered = false
    @State private var isOverWarning = false
    @State private var resetHover = HoverPopoverState()
    /// Hidden while a refresh is in flight: the spinner already says "working on it".
    private var showsWarning: Bool { warning != nil && !refreshing }

    /// The header's trailing padding: it ends the header's content on the card's corner radius.
    static let trailingPadding: CGFloat = Theme.cardCornerRadius

    init(
        provider: Provider,
        plan: String? = nil,
        warning: String? = nil,
        noticeIsConnectPrompt: Bool = false,
        refreshing: Bool = false,
        staleness: StalenessHint? = nil,
        onWarningRefresh: (() -> Void)? = nil,
        accountTitle: String? = nil,
        isUnavailable: Bool = false,
        isExpanded: Bool? = nil,
        onToggleExpand: (() -> Void)? = nil,
        onDemandResetCredits: OnDemandResetCredits? = nil
    ) {
        self.provider = provider
        self.plan = plan
        self.warning = warning
        self.noticeIsConnectPrompt = noticeIsConnectPrompt
        self.refreshing = refreshing
        self.staleness = staleness
        self.onWarningRefresh = onWarningRefresh
        self.accountTitle = accountTitle
        self.isUnavailable = isUnavailable
        self.isExpanded = isExpanded
        self.onToggleExpand = onToggleExpand
        self.onDemandResetCredits = onDemandResetCredits
    }

    /// An account whose week is spent fades, like its icon in the menu bar, whether standalone or
    /// inside a grouped provider card.
    private var nameOpacity: Double { Self.nameOpacity(isUnavailable: isUnavailable) }

    static func nameOpacity(isUnavailable: Bool) -> Double {
        isUnavailable ? Theme.unavailableOpacity : 1
    }

    /// The rows' horizontal inset, which an account sub-header aligns to on both edges.
    private static let accountHorizontalPadding: CGFloat = MeterTileLayout.horizontalPadding

    /// Yellow (≤ 7d) or red (≤ 48h) urgency for a reset credit hidden behind a collapsed card's
    /// On Demand fold; `nil` when the card is open, has no hidden reset, or the soonest reset is
    /// beyond a week (blue).
    static func hiddenResetExpirySeverity(
        isExpanded: Bool?,
        soonestExpiry: Date?,
        now: Date = Date()
    ) -> WidgetData.MeterSeverity? {
        guard isExpanded == false, let soonestExpiry else { return nil }
        let severity = WidgetData.expirySeverity(secondsRemaining: soonestExpiry.timeIntervalSince(now))
        return severity == .normal ? nil : severity
    }

    /// Urgency severity for the dot's layout slot, independent of `isExpanded`: keeping the 6pt
    /// slot present (faded to opacity 0 while expanded) prevents the trailing `Plan ›` cluster
    /// from changing width and shifting horizontally during expand/collapse spring animations.
    static func resetExpiryDotSlotSeverity(
        isExpanded: Bool?,
        soonestExpiry: Date?,
        now: Date = Date()
    ) -> WidgetData.MeterSeverity? {
        guard isExpanded != nil else { return nil }
        return hiddenResetExpirySeverity(isExpanded: false, soonestExpiry: soonestExpiry, now: now)
    }

    var body: some View {
        // Subscribe to the 30s dashboard clock whenever this expandable header carries an On Demand
        // reset expiry so crossing the 7d / 48h threshold updates live without waking static cards.
        let soonestExpiry = onDemandResetCredits?.soonestExpiry
        let _ = (isExpanded != nil && soonestExpiry != nil) ? clock?.halfMinute : nil
        let dotSlotSeverity = Self.resetExpiryDotSlotSeverity(
            isExpanded: isExpanded,
            soonestExpiry: soonestExpiry
        )
        let expirySeverity = isExpanded == false ? dotSlotSeverity : nil
        let hasResetHoverPopover = expirySeverity != nil && onDemandResetCredits != nil
        // One baseline-aligned row. The words (name, stale tag, plan) share the name's text baseline;
        // the glyphs (provider mark, spinner, notice) have no baseline of their own, so each is
        // centered on the name's cap height instead — see `centeredOnHeaderCapHeight`.
        HStack(alignment: .firstTextBaseline, spacing: Self.itemSpacing) {
            // Presentational mark; drag-to-reorder attaches to the full header at the call site.
            if accountTitle == nil {
                ProviderIcon(source: provider.icon, inset: Self.markInset)
                    .frame(width: density.headerIconSize, height: density.headerIconSize)
                    .partyPulse(partyMode)
                    .centeredOnHeaderCapHeight()
                    .opacity(nameOpacity)
            }
            // The name is the only element that gives under width pressure (the plan and the stale
            // tag below stay whole — see their comments). A name that truncates (long account labels
            // like "Claude — demo@example.com") marquees to its ending while the header is hovered —
            // the same reveal the Total Spend legend uses.
            HoverMarqueeText(
                text: accountTitle ?? container.displayName(for: provider),
                font: accountTitle == nil
                    ? .system(size: density.headerPointSize, weight: .semibold)
                    : .system(size: density.headerPointSize - 1, weight: .medium),
                isHovered: isHovered
            )
            .foregroundStyle(.primary)
            .opacity(nameOpacity)
            .layoutPriority(1)
            // Keep the "Outdated" tag whole (`fixedSize`) so width pressure truncates the
            // marquee-enabled name instead; staleness may be the only indicator without a warning glyph.
            if let staleness, !refreshing {
                Text(staleness.label)
                    .font(.system(size: density.planBadgePointSize))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .hoverTooltip(staleness.tooltip)
            }
            if refreshing {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Refreshing")
                    // No taller than the mark, so a refresh starting can't change the row's height.
                    .frame(height: density.headerIconSize)
                    .centeredOnHeaderCapHeight()
            }
            // Owns the header's spare width, so the hover target spans the row even with a short
            // title and everything after it is pinned to the trailing edge.
            Spacer(minLength: 0)
            // Trailing cluster (`• Plan ›`): hovering this compact block when an expiring reset dot
            // is showing opens the same RateLimitResetsDetail timeline popover as the row itself.
            HStack(alignment: .firstTextBaseline, spacing: Self.itemSpacing) {
                // Expiring On Demand reset indicator sits just left of the plan title. Reserve its
                // 6pt slot while expanded (at opacity 0) so expanding/collapsing never resizes the
                // trailing cluster or slides the plan name and chevron horizontally.
                if let dotSeverity = dotSlotSeverity {
                    Circle()
                        .fill(Theme.meterFill(dotSeverity))
                        .frame(width: 6, height: 6)
                        .centeredOnHeaderCapHeight()
                        .opacity(expirySeverity != nil ? 1 : 0)
                        .accessibilityHidden(expirySeverity == nil)
                        .accessibilityLabel(WidgetData.expiryStatusAccessibilityLabel(dotSeverity))
                }
                // The plan always sits at the trailing edge, so every card's is found in one place
                // whatever the name's length.
                if let plan {
                    ProviderPlanBadge(plan: plan)
                        .opacity(nameOpacity)
                        .fixedSize(horizontal: true, vertical: false)
                }
                // The warning sits at the far trailing edge — a header-level status instead of crowding
                // the name.
                // Hidden while a refresh is in flight: the spinner already says "working on it", and the
                // refresh may be about to clear the error.
                if showsWarning, let warning {
                    warningTriangle(warning)
                        .centeredOnHeaderCapHeight()
                        // Keep the warning click target above the trailing chevron's padded hit area
                        // so clicking the triangle's right edge refreshes instead of toggling expand.
                        .zIndex(1)
                        .onHover { hovering in
                            isOverWarning = hovering
                            if hovering, !resetHover.isPinned { resetHover.dismiss() }
                        }
                }
                if let isExpanded {
                    expandChevron(isExpanded: isExpanded)
                        .centeredOnHeaderCapHeight()
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard hasResetHoverPopover, !(isOverWarning && showsWarning) else {
                    if !resetHover.isPinned { resetHover.dismiss() }
                    return
                }
                if case .active = phase {
                    resetHover.inlineHover(true)
                } else {
                    resetHover.inlineHover(false)
                }
            }
            .hoverCard(
                state: resetHover,
                isEnabled: hasResetHoverPopover,
                updateKey: onDemandResetCredits
            ) {
                RateLimitResetsDetail(
                    count: onDemandResetCredits?.count ?? 0,
                    expiries: onDemandResetCredits?.expiries ?? [],
                    onPinChange: { pinned in resetHover.setPinned(pinned) },
                    claim: codexResetClaim.map { service in
                        { expiry, redeemRequestID in
                            await service.claim(creditExpiringAt: expiry, redeemRequestID: redeemRequestID)
                        }
                    }
                )
            }
        }
        // Standalone headers land on the card's corner radius; account sub-headers inside a grouped
        // card align to the 14pt horizontal inset of the tiles and rows directly beneath them.
        .padding(
            .leading,
            accountTitle == nil
                ? Theme.cardCornerRadius - density.headerIconSize * Self.markInset
                : Self.accountHorizontalPadding
        )
        .padding(.trailing, accountTitle == nil ? Self.trailingPadding : Self.accountHorizontalPadding)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        // `NSPanel.orderOut` retains this SwiftUI tree and may not deliver a hover exit (the legend
        // row's rule). Clear the hover at the panel's authoritative close signal so a reopened
        // popover can't start with a marquee still holding a scroll position from the previous
        // session, which read as the name "starting from the middle".
        .onChange(of: popoverCloseCount) { _, _ in
            isHovered = false
            isOverWarning = false
            resetHover.dismiss()
        }
        .onChange(of: showsWarning) { _, visible in
            if !visible { isOverWarning = false }
        }
        .onChange(of: isExpanded) { _, expanded in
            if expanded == true { resetHover.dismiss() }
        }
        .onChange(of: onDemandResetCredits) { _, _ in
            if !resetHover.isPinned { resetHover.dismiss() }
        }
        .onDisappear { resetHover.dismiss() }
    }

    /// Quiet disclosure chevron at the header's trailing edge: signals that the card has On Demand
    /// metrics or quick links behind it, and rotates smoothly when open.
    @ViewBuilder
    private func expandChevron(isExpanded: Bool) -> some View {
        let chevron = Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(isHovered ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(Motion.spring, value: isExpanded)
        if let onToggleExpand {
            Button(action: onToggleExpand) {
                chevron
                    .frame(width: Self.glyphHitSize, height: Self.glyphHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-((Self.glyphHitSize - Self.chevronSlotWidth) / 2))
            .accessibilityLabel(isExpanded ? "Show Less" : "Show More")
        } else {
            chevron
                .frame(width: Self.chevronSlotWidth)
                .accessibilityHidden(true)
        }
    }

    /// Notice glyph (amber warning triangle or muted key for connect prompts). Becomes a button when
    /// `onWarningRefresh` is supplied so explicit clicks can trigger an interactive refresh (including
    /// Keychain approval prompts).
    @ViewBuilder
    private func warningTriangle(_ warning: String) -> some View {
        // The connect prompt shares the slot and the click behavior but not the alarm: a muted key
        // glyph, because a login waiting to be loaded is a neutral state, not a problem.
        let glyph = Image(systemName: noticeIsConnectPrompt ? "key.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(noticeIsConnectPrompt ? AnyShapeStyle(.secondary) : Theme.notice)
        if let onWarningRefresh {
            Button(action: onWarningRefresh) {
                glyph
                    .frame(width: Self.glyphHitSize, height: Self.glyphHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Expand the 10pt glyph to a 28pt hit target while negative padding preserves its layout slot.
            .padding(-((Self.glyphHitSize - Self.warningSlotWidth) / 2))
            .hoverTooltip(Self.warningTooltip(for: warning, refreshable: true, connectPrompt: noticeIsConnectPrompt))
            .accessibilityLabel(warning)
        } else {
            // Centered in the same slot as the button branch above, so the glyph sits in exactly one
            // place whether or not it carries an action.
            glyph
                .frame(width: Self.warningSlotWidth)
                .hoverTooltip(warning)
                .accessibilityLabel(warning)
        }
    }

    /// The triangle's tooltip: the notice, plus the click affordance when the glyph is actionable —
    /// nothing else on screen says the symbol can be clicked. Provider messages are sentences ("Not
    /// logged in. Run `codex` to authenticate."), so the hint joins as one more sentence; a message
    /// that arrives without end punctuation gets a period first. A connect prompt names its own
    /// verb — the click loads the credential, it doesn't fix anything.
    static func warningTooltip(for warning: String, refreshable: Bool, connectPrompt: Bool = false) -> String {
        let trimmed = warning.trimmingCharacters(in: .whitespacesAndNewlines)
        guard refreshable, !trimmed.isEmpty else { return trimmed }
        let terminated = trimmed.last.map { ".!?".contains($0) } ?? false
        return "\(trimmed)\(terminated ? "" : ".") Click to \(connectPrompt ? "connect" : "refresh")."
    }
}

private extension View {
    /// Centers a glyph on the cap height of the header's name within a `.firstTextBaseline` row.
    /// Plain center alignment centers on the name's line box instead, whose ascender space is
    /// taller than its descender space, so a glyph rides visibly above the letters it sits beside.
    func centeredOnHeaderCapHeight() -> some View {
        alignmentGuide(.firstTextBaseline) { $0.height / 2 + ProviderSectionHeader.nameCapHeight / 2 }
    }
}

struct ProviderPlanBadge: View {
    let plan: String

    private let density = DensitySetting.compact

    var body: some View {
        // Plain text — no pill/capsule — for a cleaner header. Secondary (not tertiary): the plan
        // name is information the user reads, and tertiary on glass is reserved for inactive
        // content. The smaller point size alone keeps it subordinate to metric values.
        Text(plan)
            .font(.system(size: density.planBadgePointSize))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

struct ReorderGrip: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 16, height: 22)
            .contentShape(Rectangle())
    }
}
