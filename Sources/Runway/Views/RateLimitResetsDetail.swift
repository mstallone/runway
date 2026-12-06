import SwiftUI

/// Hover detail popover for a rate-limit-resets row: shows a soonest-first vertical timeline of
/// available reset credits (numbered severity dot, expiry time, and countdown), or an empty/unknown
/// state. When `claim` is supplied, hovering a node reveals an inline "Use" -> confirm -> claim flow
/// keyed by a per-credit idempotency UUID so retries cannot double-spend.
struct RateLimitResetsDetail: View {
    /// The row's "N available" count. Only used to disambiguate an empty `expiries` list: 0 → genuinely
    /// no credits (empty state); > 0 → credits we have but whose expiry times weren't fetched.
    let count: Int
    let expiries: [Date]
    /// Reports whether the cursor is inside the popover, so the trigger keeps it open while the cursor
    /// travels from the inline value into the popover, and closes once it leaves both.
    var onHoverChange: (Bool) -> Void
    /// Pins the popover open across the confirm / in-flight steps so a cursor slip can't tear the flow
    /// down mid-claim. `nil` when there's no claim flow (read-only timeline).
    var onPinChange: ((Bool) -> Void)?
    /// Claims the reset credit expiring at the given instant, using the given idempotency key (see the
    /// type doc). `nil` makes the timeline read-only (no "Use" affordance).
    var claim: ((_ expiry: Date, _ redeemRequestID: String) async -> ResetClaimOutcome)?

    private let density = DensitySetting.compact

    /// Max remaining occurrences per claimed expiry date, set at claim time to `currentCount - 1`,
    /// so claiming one credit never hides twin credits that share the same expiry timestamp.
    @State private var claimedDateCaps: [Date: Int] = [:]
    /// Total credits claimed in this popover session (for the count-only fallback subtraction).
    @State private var claimedCount = 0
    /// The node currently in its inline confirm step, or being claimed, keyed by unique `Entry.Key`.
    @State private var confirmingKey: Entry.Key?
    @State private var claimingKey: Entry.Key?
    /// The node the cursor is currently over (drives the "Use" reveal).
    @State private var hoveredKey: Entry.Key?
    /// Per-credit idempotency keys, minted the first time a credit enters confirm and reused for every
    /// retry of that credit — cleared once a credit resolves so twin expiries get fresh keys.
    @State private var redeemRequestIDs: [Entry.Key: String] = [:]
    /// The result banner shown above the timeline after a claim resolves.
    @State private var banner: Banner?
    /// Set after a successful reset or `nothing_to_reset` server verdict in this popover session;
    /// disables remaining "Use" buttons until the popover closes and resets `@State`.
    @State private var nothingToReset = false

    private static let width: CGFloat = 250

    /// A claim in flight or awaiting confirmation — freezes the other nodes so only one claim happens at
    /// a time and the focus stays on the active node.
    private var claimInProgress: Bool { confirmingKey != nil || claimingKey != nil }

    /// The credits still shown: the supplied expiries capped per claimed date so twin expiries survive.
    private var visibleExpiries: [Date] {
        Self.filteredExpiries(expiries, caps: claimedDateCaps)
    }

    static func filteredExpiries(_ expiries: [Date], caps: [Date: Int]) -> [Date] {
        guard !caps.isEmpty else { return expiries }
        var keptByDate: [Date: Int] = [:]
        return expiries.filter { date in
            guard let cap = caps[date] else { return true }
            let kept = keptByDate[date, default: 0]
            guard kept < cap else { return false }
            keptByDate[date] = kept + 1
            return true
        }
    }

    var body: some View {
        let visible = visibleExpiries
        let resolvedContent = Self.content(count: max(0, count - claimedCount), expiries: visible)
        let visibleKeys: Set<Entry.Key> = {
            if case .timeline(let entries) = resolvedContent {
                return Set(entries.map(\.key))
            }
            return []
        }()
        VStack(alignment: .leading, spacing: 8) {
            if let banner {
                bannerView(banner)
                    // Unfold from the top edge as the claimed node collapses below — one combined motion.
                    .transition(.scaleOrInstant(scale: 0.95, anchor: .top))
            }
            // The claim's forced refresh can remove the in-flight credit from `expiries` a beat before
            // the outcome resolves; keep the "Resetting…" row alive across that gap so the spinner
            // hands off to the banner instead of blinking out. While that detached row shows, only a
            // surviving timeline renders under it — the empty/unknown states are suppressed, because
            // "You have no rate limit resets" under a still-running spinner reads as a contradiction.
            if let claimingKey, !visibleKeys.contains(claimingKey) {
                claimingRow().transition(.opacity)
                if case .timeline(let entries) = resolvedContent {
                    timeline(entries)
                }
            } else {
                switch resolvedContent {
                case .timeline(let entries): timeline(entries)
                case .unknownExpiries(let count): unknownExpiriesState(count)
                case .empty: emptyState
                }
            }
        }
        .padding(14)
        .frame(width: Self.width)
        // Report the ideal (content-hugging) height as the fixed size, so collapsing the confirm card
        // back to a one-line node shrinks the popover again — without this, NSPopover keeps the largest
        // height it has ever measured (it grows on Use but never scales back on Cancel).
        .fixedSize(horizontal: false, vertical: true)
        .onContinuousHover { phase in
            switch phase {
            case .active: onHoverChange(true)
            case .ended: onHoverChange(false)
            }
        }
        // The credits can change under an open (pinned) popover — a background refresh, or the claim's
        // own forced refresh. If the credit awaiting confirmation vanished, fold the confirm card away
        // (and release the pin) rather than stranding a pinned popover whose active node no longer
        // exists. An in-flight claim is left alone: its outcome handler owns the state.
        .onChange(of: expiries) { _, newValue in
            if let confirming = confirmingKey {
                let remaining = Self.filteredExpiries(newValue, caps: claimedDateCaps)
                let matchingCount = remaining.filter { $0 == confirming.date }.count
                if confirming.ordinal >= matchingCount {
                    cancelConfirm()
                }
            }
        }
    }

    /// Centered "no resets" state — an invitation-free statement, not an apology, matching the app's
    /// other empty copy.
    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "clock.badge.xmark")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("You have no rate limit resets")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    /// Shown when the row has credits but their per-credit expiry list wasn't fetched (the usage-body
    /// count fallback): state the count so the popover never contradicts the row's "N available", and
    /// say plainly that the expiry times aren't available rather than implying there are none.
    private func unknownExpiriesState(_ count: Int) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "clock.badge.questionmark")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("\(count) available")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.primary)
            Text("Expiry times unavailable")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    /// The nodes, connected top-to-bottom by a hairline rail so the credits read as a soonest-first
    /// sequence. The numbered dot always lives in the left rail column — never inside a node's content —
    /// so an expanded node (the confirm card) keeps its dot on the rail, top-aligned with its first line,
    /// and the connector runs unbroken down to the next node.
    private func timeline(_ entries: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Identity by expiry instant, not positional index: after a claim removes a node the others
            // renumber, and index identity would read as "every row replaced" instead of one row leaving
            // — date identity lets the removal collapse while the survivors slide up. `key` adds an
            // ordinal so several resets sharing one deadline (a Claude grant with 2 left) stay distinct.
            ForEach(entries, id: \.key) { entry in
                let isFirst = entry.id == 0
                let isLast = entry.id == entries.count - 1
                HStack(alignment: .top, spacing: 10) {
                    rail(for: entry, isFirst: isFirst, isLast: isLast, dotCenterY: dotCenterY(for: entry))
                    node(entry)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// Where the dot's center sits from the top of the row, so the rail can place the dot and route the
    /// connector through it. A single-line node centers the dot on its one line; the confirm card aligns
    /// it with the card's first line ("Use this reset?") rather than the card's middle.
    private func dotCenterY(for entry: Entry) -> CGFloat {
        confirmingKey == entry.key ? confirmCardPadding + 9 : nodeHeight / 2
    }

    /// Two-segment hairline rail (fixed top to `dotCenterY`, flexible bottom to row bottom) with the
    /// numbered dot overlaid. Uses flexible `Rectangle` segments rather than `GeometryReader` so the
    /// rail reliably stretches to tall confirm cards inside the `HStack`.
    private func rail(for entry: Entry, isFirst: Bool, isLast: Bool, dotCenterY: CGFloat) -> some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Rectangle().fill(.quaternary).frame(width: 1.5).frame(height: dotCenterY)
                    .opacity(isFirst ? 0 : 1)
                Rectangle().fill(.quaternary).frame(width: 1.5).frame(maxHeight: .infinity)
                    .opacity(isLast ? 0 : 1)
            }
            numberedDot(entry).padding(.top, dotCenterY - 9)
        }
        .frame(width: 18)
        .accessibilityHidden(true)
    }

    private func numberedDot(_ entry: Entry) -> some View {
        ZStack {
            Circle().fill(Theme.meterFill(entry.severity)).frame(width: 18, height: 18)
            Text("\(entry.number)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Self.numberColor(entry.severity))
        }
    }

    /// The number sits on a saturated system fill, so it takes the fill's paired foreground: dark on the
    /// bright yellow, white on the blue and red.
    private static func numberColor(_ severity: WidgetData.MeterSeverity) -> Color {
        severity == .warning ? .black : .white
    }

    /// One timeline node's content (no dot — that lives on the rail): the read-only/claimable line, or,
    /// when it's the active node, the inline confirm or in-flight treatment.
    @ViewBuilder
    private func node(_ entry: Entry) -> some View {
        if confirmingKey == entry.key {
            confirmRow(entry)
                // Grow out of / collapse back into the one-line node it replaces: anchored at the top so
                // the first line (which the rail dot aligns to) stays put while the card unfolds below it.
                .transition(.scaleOrInstant(scale: 0.95, anchor: .top))
        } else if claimingKey == entry.key {
            claimingRow()
                .transition(.opacity)
        } else {
            row(entry)
                // Freeze and fade the other nodes while a claim is being confirmed or run, so only the
                // active node reads as live.
                .opacity(claimInProgress ? 0.45 : 1)
                .allowsHitTesting(!claimInProgress)
                .transition(.opacity)
        }
    }

    /// Fixed height for resting nodes so swapping the countdown for "Use" on hover does not shift rows.
    private var nodeHeight: CGFloat { density.supportingPointSize + 18 }
    /// Inner padding of the confirm card, shared with `dotCenterY` so the rail dot lines up with the
    /// card's first line.
    private let confirmCardPadding: CGFloat = 10

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 8) {
            Text(entry.time)
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing(entry)
        }
        .frame(height: nodeHeight)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredKey = entry.key }
            else if hoveredKey == entry.key { hoveredKey = nil }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.accessibilityLabel)
        .accessibilityAction(named: Text("Use")) {
            guard claim != nil, !claimInProgress, !nothingToReset else { return }
            beginConfirm(entry.key)
        }
    }

    /// The trailing control on a resting node: the "Use" button when the row is claimable and hovered,
    /// otherwise the countdown. When usage is already at 0% the button is present but disabled, with the
    /// reason in its tooltip rather than as inline text. Native small bordered button — no accent fill.
    @ViewBuilder
    private func trailing(_ entry: Entry) -> some View {
        // A quick crossfade between the countdown and the Use button (both transitions are opacity-only;
        // the animation rides `hoveredKey`), so the reveal reads as a fade, not a pop.
        Group {
            if claim != nil, hoveredKey == entry.key, !claimInProgress {
                Button("Use") { beginConfirm(entry.key) }
                    .controlSize(.small)
                    .disabled(nothingToReset)
                    .hoverTooltip(nothingToReset ? "Nothing to reset right now" : nil)
                    .transition(.opacity)
            } else if let countdown = entry.countdown {
                Text(countdown)
                    .font(.system(size: density.supportingPointSize))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: hoveredKey)
    }

    /// The active node's inline confirm: a short scope-aware question and Reset / Cancel. The numbered
    /// dot stays on the rail (top-aligned with the question), so this is just the card body — no modal,
    /// the claim stays inside the popover.
    private func confirmRow(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Use this reset?")
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.primary)
            Text("Immediately reset your usage limits. This can't be undone.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { runClaim(entry.key) } label: {
                    Text("Reset").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button { cancelConfirm() } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(confirmCardPadding)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.5))
        }
        .padding(.vertical, 4)
    }

    /// The active node while the claim runs — the dot stays on the rail; the content reads "Resetting…"
    /// with a trailing spinner.
    private func claimingRow() -> some View {
        HStack(spacing: 8) {
            Text("Resetting your usage…")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            ProgressView().controlSize(.small)
        }
        .frame(height: nodeHeight)
    }

    /// The result banner: a leading icon and a short line, tinted by outcome (green success, blue info,
    /// amber/red for the unavailable and failure cases).
    private func bannerView(_ banner: Banner) -> some View {
        HStack(spacing: 8) {
            Image(systemName: banner.icon)
                .font(.system(size: 14))
                .foregroundStyle(banner.tint)
                .accessibilityHidden(true)
            Text(banner.text)
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(banner.tint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(banner.tint.opacity(0.12))
        }
    }

    // MARK: - Claim flow actions

    /// One clock for every claim-flow layout change (card expand/collapse, node swap, banner, credit
    /// removal), so the rail, the rows, and the popover height all move together.
    private static var flowAnimation: Animation { Motion.snappy }

    private func beginConfirm(_ key: Entry.Key) {
        if redeemRequestIDs[key] == nil {
            redeemRequestIDs[key] = UUID().uuidString
        }
        withAnimation(Self.flowAnimation) {
            banner = nil
            hoveredKey = nil
            confirmingKey = key
        }
        onPinChange?(true)
    }

    private func cancelConfirm() {
        withAnimation(Self.flowAnimation) {
            confirmingKey = nil
        }
        onPinChange?(false)
    }

    private func runClaim(_ key: Entry.Key) {
        guard let claim else { return }
        // Reuse the key minted at confirm time; minting here as a fallback covers only a state loss
        // between confirm and click (popover teardown re-runs confirm first).
        let redeemRequestID = redeemRequestIDs[key] ?? UUID().uuidString
        withAnimation(Self.flowAnimation) {
            confirmingKey = nil
            claimingKey = key
        }
        Task {
            let outcome = await claim(key.date, redeemRequestID)
            withAnimation(Self.flowAnimation) {
                claimingKey = nil
                apply(outcome, for: key)
            }
            onPinChange?(false)
        }
    }

    private func recordClaimedOccurrence(for key: Entry.Key) {
        // `runClaim`'s Task captures the pre-claim `expiries` value on this struct, so even when the
        // claim service refreshes the parent store before returning, `visibleExpiries` here still
        // reflects the pre-claim count for `key.date` and capping to `count - 1` removes one twin.
        let currentVisibleForDate = visibleExpiries.filter { $0 == key.date }.count
        claimedDateCaps[key.date] = max(0, currentVisibleForDate - 1)
        claimedCount += 1
        redeemRequestIDs.removeValue(forKey: key)
    }

    private func apply(_ outcome: ResetClaimOutcome, for key: Entry.Key) {
        switch outcome {
        case .success:
            recordClaimedOccurrence(for: key)
            nothingToReset = true
            banner = .init(text: "Usage limits reset.", icon: "checkmark.circle.fill", tint: .green)
        case .nothingToReset:
            nothingToReset = true
            banner = .init(text: "Your usage doesn't need a reset yet.", icon: "info.circle.fill", tint: .accentColor)
        case .noCredit:
            recordClaimedOccurrence(for: key)
            banner = .init(text: "That reset isn't available.", icon: "exclamationmark.triangle.fill", tint: .orange)
        case .failed:
            banner = .init(text: "Couldn't reset usage. Please try again.", icon: "xmark.circle.fill", tint: .red)
        }
    }

    /// The tint + glyph for a result banner.
    struct Banner: Equatable {
        let text: String
        let icon: String
        let tint: Color
    }

    /// What the body renders, resolved once from the count and expiry list so the "empty vs. count-only
    /// vs. timeline" choice is unit-testable and can't drift between the view and its tests.
    enum Content: Equatable {
        case timeline([Entry])
        case unknownExpiries(count: Int)
        case empty
    }

    /// Empty `expiries` is ambiguous: a genuinely empty balance (`count == 0`) shows the empty state,
    /// but a positive `count` with no expiries means the dedicated expiry fetch was unavailable and the
    /// row fell back to the usage-body count — show that count rather than "no resets".
    static func content(count: Int, expiries: [Date], now: Date = Date()) -> Content {
        let entries = entries(from: expiries, now: now)
        if !entries.isEmpty { return .timeline(entries) }
        if count > 0 { return .unknownExpiries(count: count) }
        return .empty
    }

    /// One timeline node's display strings, derived from a credit's expiry instant. Pure and static so
    /// the phrasing is unit-testable without a view.
    struct Entry: Identifiable, Equatable {
        let id: Int          // 0-based row index (soonest first)
        let number: Int      // 1-based reset number, shown inside the dot
        let date: Date       // the credit's expiry instant — identity for the claim flow
        let key: Key         // view identity: the expiry plus its ordinal among equal expiries
        let severity: WidgetData.MeterSeverity
        let time: String       // exact expiry, e.g. "Jul 12 at 5:30 PM"; "Expiring soon" when imminent
        let countdown: String? // "12d 18h"; nil when imminent (no useful countdown to show)

        struct Key: Hashable {
            let date: Date
            let ordinal: Int
        }

        var accessibilityLabel: String {
            "Reset \(number), \(time)" + (countdown.map { ", expires in \($0)" } ?? "")
        }
    }

    /// Builds soonest-first timeline entries from expiry instants. Imminence (<=5m or past-due) keys
    /// off the relative formatter so both absolute and countdown text agree on "Expiring soon".
    static func entries(from expiries: [Date], now: Date = Date()) -> [Entry] {
        var seen: [Date: Int] = [:]
        return expiries.sorted().enumerated().map { index, date in
            let ordinal = seen[date, default: 0]
            seen[date] = ordinal + 1
            let relative = Formatters.whenLabel(at: date, mode: .relative, now: now)
            let absolute = Formatters.whenLabel(at: date, mode: .absolute, now: now)
            let imminent = (relative == nil || relative == Formatters.imminent)
            return Entry(
                id: index,
                number: index + 1,
                date: date,
                key: Entry.Key(date: date, ordinal: ordinal),
                severity: WidgetData.expirySeverity(secondsRemaining: date.timeIntervalSince(now)),
                time: (imminent || absolute == nil) ? "Expiring soon" : absolute!,
                countdown: imminent ? nil : relative
            )
        }
    }
}
