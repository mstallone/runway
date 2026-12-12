import SwiftUI

/// Hover inspect card for rate-limit resets: shared header ("Rate Limit Resets" + count) and a
/// soonest-first vertical timeline of available reset credits (numbered severity dot, exact expiry
/// time, and explicit "Expires in …" countdown), or an empty/unknown state. When `claim` is supplied
/// (Codex), each node shows a quiet inline "Use" button that expands into an inline confirm -> claim
/// flow keyed by a per-credit idempotency UUID so retries cannot double-spend.
struct RateLimitResetsDetail: View {
    /// The row's "N available" count. Disambiguates an empty `expiries` list: 0 -> genuinely no
    /// credits (empty state); > 0 -> credits whose per-credit expiry times weren't fetched.
    let count: Int
    let expiries: [Date]
    /// Pins the floating card open across the confirm / in-flight steps so a cursor slip can't tear
    /// the flow down mid-claim. `nil` when there's no claim flow (read-only timeline).
    var onPinChange: ((Bool) -> Void)?
    /// Claims the reset credit expiring at the given instant, using the given idempotency key.
    /// `nil` makes the timeline read-only (no "Use" button).
    var claim: ((_ expiry: Date, _ redeemRequestID: String) async -> ResetClaimOutcome)?

    private let density = DensitySetting.compact

    /// Max remaining occurrences per claimed expiry date, set at claim time to `currentCount - 1`,
    /// so claiming one credit never hides twin credits that share the same expiry timestamp.
    @State private var claimedDateCaps: [Date: Int] = [:]
    /// Cap the pre-claim count so a refreshed count never loses the same credit twice.
    @State private var countBeforeLastClaim: Int?
    /// The node currently in its inline confirm step, or being claimed, keyed by unique `Entry.Key`.
    @State private var confirmingKey: Entry.Key?
    @State private var claimingKey: Entry.Key?
    /// Per-credit idempotency keys, minted the first time a credit enters confirm and reused for every
    /// retry of that credit — cleared once a credit resolves so twin expiries get fresh keys.
    @State private var redeemRequestIDs: [Entry.Key: String] = [:]
    /// The result banner shown above the timeline after a claim resolves.
    @State private var banner: Banner?
    /// Set after a successful reset or `nothing_to_reset` server verdict in this session; disables
    /// remaining "Use" buttons until the card closes and resets `@State`.
    @State private var nothingToReset = false

    private static let width: CGFloat = 236

    /// A claim in flight or awaiting confirmation — freezes the other nodes so only one claim happens
    /// at a time and the focus stays on the active node.
    private var claimInProgress: Bool { confirmingKey != nil || claimingKey != nil }

    enum UseState {
        case hidden, disabled, enabled
    }

    func useState(claimInProgress: Bool, nothingToReset: Bool) -> UseState {
        guard claim != nil, !claimInProgress else { return .hidden }
        return nothingToReset ? .disabled : .enabled
    }

    private var useState: UseState {
        useState(claimInProgress: claimInProgress, nothingToReset: nothingToReset)
    }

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

    static func remainingCount(reported: Int, beforeLastClaim: Int?) -> Int {
        guard let beforeLastClaim else { return reported }
        return min(reported, max(0, beforeLastClaim - 1))
    }

    private var remainingCount: Int {
        Self.remainingCount(reported: count, beforeLastClaim: countBeforeLastClaim)
    }

    var body: some View {
        let visible = visibleExpiries
        let resolvedContent = Self.content(count: remainingCount, expiries: visible)
        let visibleKeys: Set<Entry.Key> = {
            if case .timeline(let entries, _) = resolvedContent {
                return Set(entries.map(\.key))
            }
            return []
        }()
        VStack(alignment: .leading, spacing: HoverDetailMetrics.sectionSpacing) {
            HoverDetailHeader(title: "Rate Limit Resets") {
                Text("\(remainingCount) available")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            HoverDetailDivider()
            if let banner {
                bannerView(banner)
                    .transition(.scaleOrInstant(scale: 0.95, anchor: .top))
            }
            // The claim's forced refresh can remove the in-flight credit from `expiries` a beat before
            // the outcome resolves; keep the "Resetting…" row alive across that gap so the spinner
            // hands off to the banner instead of blinking out.
            if let claimingKey, !visibleKeys.contains(claimingKey) {
                claimingRow().transition(.opacity)
                if case .timeline(let entries, _) = resolvedContent {
                    timeline(entries)
                }
            } else {
                switch resolvedContent {
                case .timeline(let entries, let unknownCount):
                    timeline(entries)
                    if unknownCount > 0 {
                        Text("Expiry unknown for \(unknownCount) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                case .unknownExpiries(let count): unknownExpiriesState(count)
                case .empty: emptyState
                }
            }
        }
        .padding(.horizontal, HoverDetailMetrics.horizontalPadding)
        .padding(.vertical, HoverDetailMetrics.verticalPadding)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        // If a background refresh drops the credit awaiting confirmation, fold the confirm card away
        // and release the pin rather than stranding a pinned card whose active node no longer exists.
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

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "clock.badge.xmark")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("You have no rate limit resets")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private func unknownExpiriesState(_ count: Int) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "clock.badge.questionmark")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("\(count) available")
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.primary)
            Text("Expiry times unavailable")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private func timeline(_ entries: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries, id: \.key) { entry in
                let isFirst = entry.id == 0
                let isLast = entry.id == entries.count - 1
                HStack(alignment: .top, spacing: 8) {
                    rail(for: entry, isFirst: isFirst, isLast: isLast, dotCenterY: dotCenterY(for: entry))
                    node(entry)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// Vertical center of the numbered dot from the top of its row so the connector rail routes
    /// cleanly through every dot whether the node is resting or expanded into a confirm card.
    private func dotCenterY(for entry: Entry) -> CGFloat {
        confirmingKey == entry.key ? confirmCardPadding + 8 : nodeHeight / 2
    }

    private func rail(for entry: Entry, isFirst: Bool, isLast: Bool, dotCenterY: CGFloat) -> some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Rectangle().fill(.quaternary).frame(width: 1.5).frame(height: dotCenterY)
                    .opacity(isFirst ? 0 : 1)
                Rectangle().fill(.quaternary).frame(width: 1.5).frame(maxHeight: .infinity)
                    .opacity(isLast ? 0 : 1)
            }
            numberedDot(entry).padding(.top, dotCenterY - 8)
        }
        .frame(width: 16)
        .accessibilityHidden(true)
    }

    private func numberedDot(_ entry: Entry) -> some View {
        ZStack {
            Circle().fill(Theme.meterFill(entry.severity)).frame(width: 16, height: 16)
            Text("\(entry.number)")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Self.numberColor(entry.severity))
        }
    }

    private static func numberColor(_ severity: WidgetData.MeterSeverity) -> Color {
        severity == .warning ? .black : .white
    }

    @ViewBuilder
    private func node(_ entry: Entry) -> some View {
        if confirmingKey == entry.key {
            confirmRow(entry)
                .transition(.scaleOrInstant(scale: 0.95, anchor: .top))
        } else if claimingKey == entry.key {
            claimingRow()
                .transition(.opacity)
        } else {
            row(entry)
                .opacity(claimInProgress ? 0.45 : 1)
                .allowsHitTesting(!claimInProgress)
                .transition(.opacity)
        }
    }

    private var nodeHeight: CGFloat { 30 }
    private let confirmCardPadding: CGFloat = 8

    private func row(_ entry: Entry) -> some View {
        HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 0.5) {
                Text(entry.time)
                    .font(.system(size: density.supportingPointSize, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let countdown = entry.countdown {
                    Text("Expires in \(countdown)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if useState != .hidden {
                ResetUseChip(disabled: useState == .disabled) { beginConfirm(entry.key) }
                    .hoverTooltip(nothingToReset ? "Nothing to reset right now" : nil)
            }
        }
        .frame(height: nodeHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.accessibilityLabel)
        .accessibilityActions {
            if useState == .enabled {
                Button("Use") { beginConfirm(entry.key) }
            }
        }
    }

    private func confirmRow(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Use this reset?")
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.primary)
            Text("Immediately reset your usage limits. This can't be undone.")
                .font(.system(size: 10))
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

    private static var flowAnimation: Animation { Motion.snappy }

    private func beginConfirm(_ key: Entry.Key) {
        guard useState == .enabled else { return }
        if redeemRequestIDs[key] == nil {
            redeemRequestIDs[key] = UUID().uuidString
        }
        withAnimation(Self.flowAnimation) {
            banner = nil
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
        let currentVisibleForDate = visibleExpiries.filter { $0 == key.date }.count
        claimedDateCaps[key.date] = max(0, currentVisibleForDate - 1)
        countBeforeLastClaim = remainingCount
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

    struct Banner: Equatable {
        let text: String
        let icon: String
        let tint: Color
    }

    enum Content: Equatable {
        case timeline([Entry], unknownCount: Int)
        case unknownExpiries(count: Int)
        case empty
    }

    static func content(count: Int, expiries: [Date], now: Date = Date()) -> Content {
        guard count > 0 else { return .empty }
        guard !expiries.isEmpty, expiries.count <= count else { return .unknownExpiries(count: count) }
        return .timeline(entries(from: expiries, now: now), unknownCount: count - expiries.count)
    }

    struct Entry: Identifiable, Equatable {
        let id: Int
        let number: Int
        let date: Date
        let key: Key
        let severity: WidgetData.MeterSeverity
        let time: String
        let countdown: String?

        struct Key: Hashable {
            let date: Date
            let ordinal: Int
        }

        var accessibilityLabel: String {
            "Reset \(number), \(time)" + (countdown.map { ", expires in \($0)" } ?? "")
        }
    }

    static func entries(from expiries: [Date], now: Date = Date()) -> [Entry] {
        var seen: [Date: Int] = [:]
        return expiries.sorted().enumerated().map { index, date in
            let ordinal = seen[date, default: 0]
            seen[date] = ordinal + 1
            let relative = Formatters.whenLabel(at: date, mode: .relative, now: now)
            let absolute = Formatters.whenLabel(at: date, mode: .absolute, now: now)
            let imminent = (relative == nil || relative == Formatters.imminent)
            let displayTime: String = {
                guard !imminent, let absolute else { return "Expiring soon" }
                guard let first = absolute.first else { return absolute }
                return first.uppercased() + absolute.dropFirst()
            }()
            return Entry(
                id: index,
                number: index + 1,
                date: date,
                key: Entry.Key(date: date, ordinal: ordinal),
                severity: WidgetData.expirySeverity(secondsRemaining: date.timeIntervalSince(now)),
                time: displayTime,
                countdown: imminent ? nil : relative
            )
        }
    }
}

/// Quiet flat pill button for inline Codex reset redemption inside the hover card — avoids chunky
/// raised system-bezel buttons on every timeline row.
private struct ResetUseChip: View {
    let disabled: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("Use")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isHovered && !disabled ? .primary : .secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered && !disabled ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quaternary))
                }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}
