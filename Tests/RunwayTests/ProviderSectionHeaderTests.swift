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
