import AppKit
import SwiftUI
import XCTest
@testable import Runway

@MainActor
final class ProviderSectionHeaderTests: XCTestCase {
    func testActionableWarningTooltipAppendsTheClickAffordance() {
        // Clicking the triangle refreshes the provider, and nothing else on screen says so — the
        // tooltip has to carry the affordance. Provider messages already end in a period, so the
        // hint joins as one more sentence.
        XCTAssertEqual(
            ProviderSectionHeader.warningTooltip(
                for: ClaudeAuthError.codePermissionDenied.localizedDescription,
                refreshable: true
            ),
            "Keychain access to the Claude Code login was declined. Refresh and choose Always Allow when macOS asks. Click to refresh."
        )
        // A message that arrives without end punctuation (an HTTP failure line) gets a period first,
        // so the hint never runs into it.
        XCTAssertEqual(
            ProviderSectionHeader.warningTooltip(for: "Refresh failed", refreshable: true),
            "Refresh failed. Click to refresh."
        )
        XCTAssertEqual(
            ProviderSectionHeader.warningTooltip(for: "Where did the data go?", refreshable: true),
            "Where did the data go? Click to refresh."
        )
    }

    func testNonActionableWarningTooltipStaysTheBareMessage() {
        // The reorder preview's triangle carries no action, so promising a click there would lie.
        XCTAssertEqual(
            ProviderSectionHeader.warningTooltip(for: "Token expired.", refreshable: false),
            "Token expired."
        )
        // An all-whitespace message resolves to empty (hoverTooltip's "no tooltip" case) rather than
        // a bare "Click to refresh." with nothing to explain it.
        XCTAssertEqual(ProviderSectionHeader.warningTooltip(for: "  ", refreshable: true), "")
    }

    func testExhaustedAccountFadesStandaloneAndInsideGroupedCard() {
        XCTAssertEqual(ProviderSectionHeader.nameOpacity(isUnavailable: true), Theme.unavailableOpacity)
        XCTAssertEqual(ProviderSectionHeader.nameOpacity(isUnavailable: false), 1)
    }

    func testHiddenResetExpirySeverityShowsOnlyYellowAndRedWhileCollapsed() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let beyondWeek = now.addingTimeInterval(WidgetData.expiryWarningWindow + 60)
        let withinWeek = now.addingTimeInterval(WidgetData.expiryWarningWindow - 60)
        let withinTwoDays = now.addingTimeInterval(WidgetData.expiryCriticalWindow - 60)

        // > 7 days (blue) stays quiet in the header.
        XCTAssertNil(ProviderSectionHeader.hiddenResetExpirySeverity(isExpanded: false, soonestExpiry: beyondWeek, now: now))
        // <= 7 days (yellow) and <= 48 hours (red) surface while collapsed.
        XCTAssertEqual(
            ProviderSectionHeader.hiddenResetExpirySeverity(isExpanded: false, soonestExpiry: withinWeek, now: now),
            .warning
        )
        XCTAssertEqual(
            ProviderSectionHeader.hiddenResetExpirySeverity(isExpanded: false, soonestExpiry: withinTwoDays, now: now),
            .critical
        )
        // Once expanded (or when the card has no On Demand chevron), the header indicator disappears.
        XCTAssertNil(ProviderSectionHeader.hiddenResetExpirySeverity(isExpanded: true, soonestExpiry: withinTwoDays, now: now))
        XCTAssertNil(ProviderSectionHeader.hiddenResetExpirySeverity(isExpanded: nil, soonestExpiry: withinTwoDays, now: now))
        XCTAssertNil(ProviderSectionHeader.hiddenResetExpirySeverity(isExpanded: false, soonestExpiry: nil, now: now))
    }

    func testResetExpiryDotSlotSeverityStaysStableAcrossExpandAndCollapse() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let beyondWeek = now.addingTimeInterval(WidgetData.expiryWarningWindow + 60)
        let withinWeek = now.addingTimeInterval(WidgetData.expiryWarningWindow - 60)
        let withinTwoDays = now.addingTimeInterval(WidgetData.expiryCriticalWindow - 60)

        // Keeping the dot slot severity constant across `isExpanded` false <-> true keeps the
        // trailing `Plan ›` HStack width identical during expand/collapse animations.
        XCTAssertEqual(
            ProviderSectionHeader.resetExpiryDotSlotSeverity(isExpanded: false, soonestExpiry: withinWeek, now: now),
            .warning
        )
        XCTAssertEqual(
            ProviderSectionHeader.resetExpiryDotSlotSeverity(isExpanded: true, soonestExpiry: withinWeek, now: now),
            .warning
        )
        XCTAssertEqual(
            ProviderSectionHeader.resetExpiryDotSlotSeverity(isExpanded: true, soonestExpiry: withinTwoDays, now: now),
            .critical
        )
        // Non-expandable headers and non-urgent expiries reserve no dot slot.
        XCTAssertNil(ProviderSectionHeader.resetExpiryDotSlotSeverity(isExpanded: nil, soonestExpiry: withinTwoDays, now: now))
        XCTAssertNil(ProviderSectionHeader.resetExpiryDotSlotSeverity(isExpanded: false, soonestExpiry: beyondWeek, now: now))
        XCTAssertNil(ProviderSectionHeader.resetExpiryDotSlotSeverity(isExpanded: true, soonestExpiry: nil, now: now))
    }

    func testHoverCardPreservesChildViewIdentityWhenIsEnabledToggles() {
        @MainActor final class MountTracker {
            var appearCount = 0
        }
        struct HostView: View {
            let isEnabled: Bool
            let tooltipsDisabled: Bool
            let hoverState: HoverPopoverState
            let tracker: MountTracker

            var body: some View {
                Text("Ultra")
                    .onAppear { tracker.appearCount += 1 }
                    .hoverCard(state: hoverState, isEnabled: isEnabled, updateKey: 0) {
                        Text("Popover")
                    }
                    .environment(\.hoverTooltipsDisabled, tooltipsDisabled)
            }
        }

        let tracker = MountTracker()
        let hoverState = HoverPopoverState()
        let hosting = NSHostingView(
            rootView: HostView(isEnabled: true, tooltipsDisabled: false, hoverState: hoverState, tracker: tracker)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(tracker.appearCount, 1)

        // Mark the hover card presented/pinned, then disable it: identity stays intact AND state dismisses cleanly.
        hoverState.setPinned(true)
        hoverState.inlineHover(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Toggling `isEnabled` and `hoverTooltipsDisabled` must keep the wrapped view's structural
        // identity intact instead of remounting it.
        hosting.rootView = HostView(isEnabled: false, tooltipsDisabled: false, hoverState: hoverState, tracker: tracker)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hoverState.isPresented)
        XCTAssertFalse(hoverState.isPinned)

        hosting.rootView = HostView(isEnabled: true, tooltipsDisabled: true, hoverState: hoverState, tracker: tracker)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.rootView = HostView(isEnabled: true, tooltipsDisabled: false, hoverState: hoverState, tracker: tracker)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(tracker.appearCount, 1)
    }

    func testResolvedCardOnDemandResetCreditsOnlyInspectsOnDemandRowsWithData() {
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor.values(
            id: "claude.rateLimitResets",
            provider: provider,
            title: "Rate Limit Resets",
            metricLabel: "Rate Limit Resets",
            showsResetExpiries: true
        )
        let widget = PlacedWidget(descriptorID: descriptor.id)
        let soon = Date(timeIntervalSince1970: 1_780_010_000)
        let later = soon.addingTimeInterval(86_400)

        var withExpiries = descriptor.sample
        withExpiries.hasData = true
        withExpiries.values = [MetricValue(number: 2, kind: .count, label: "available")]
        withExpiries.expiriesAt = [later, soon]
        let onDemandRow = ResolvedRow(widget: widget, descriptor: descriptor, data: withExpiries)

        var emptyData = descriptor.sample
        emptyData.hasData = false
        emptyData.expiriesAt = [soon]
        let emptyRow = ResolvedRow(widget: widget, descriptor: descriptor, data: emptyData)

        let group = ProviderGroup(provider: provider, alwaysShownWidgets: [], expandedWidgets: [widget])

        // On Demand with data -> surfaces count, expiries, and soonest expiry.
        let onDemandCard = ResolvedCard(
            group: group,
            message: nil,
            isExpanded: false,
            hasExpandedContent: true,
            alwaysRows: [],
            expandedRows: [onDemandRow],
            condensedIDs: []
        )
        XCTAssertEqual(onDemandCard.onDemandResetCredits, OnDemandResetCredits(count: 2, expiries: [later, soon]))
        XCTAssertEqual(onDemandCard.onDemandResetCredits?.soonestExpiry, soon)

        // Always Visible (above On Demand) -> does NOT surface in header.
        let alwaysVisibleCard = ResolvedCard(
            group: group,
            message: nil,
            isExpanded: false,
            hasExpandedContent: false,
            alwaysRows: [onDemandRow],
            expandedRows: [],
            condensedIDs: []
        )
        XCTAssertNil(alwaysVisibleCard.onDemandResetCredits)

        // On Demand row with no data -> does NOT surface.
        let emptyCard = ResolvedCard(
            group: group,
            message: nil,
            isExpanded: false,
            hasExpandedContent: true,
            alwaysRows: [],
            expandedRows: [emptyRow],
            condensedIDs: []
        )
        XCTAssertNil(emptyCard.onDemandResetCredits)
    }
}
