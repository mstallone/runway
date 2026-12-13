import AppKit
import SwiftUI
import XCTest
@testable import Runway

@MainActor
final class HoverCardSizingTests: XCTestCase {
    func testPartialTimelineKeepsItsFooterWhileClaimedCreditDisappears() {
        let claimed = Date()
        let remaining = claimed.addingTimeInterval(3600)
        let key = RateLimitResetsDetail.Entry.Key(date: claimed, ordinal: 0)
        func height(count: Int) -> CGFloat {
            let card = RateLimitResetsDetail(count: count, expiries: [remaining])
            let content = RateLimitResetsDetail.content(count: count, expiries: [remaining])
            let rows = VStack { card.creditRows(content, claimingKey: key) }
            return NSHostingView(rootView: rows.frame(width: 236)).fittingSize.height
        }
        XCTAssertGreaterThan(height(count: 2), height(count: 1))
    }

    func testPinnedResetCardCanShrinkAndGrowWithoutLockingPanelHeight() throws {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        let anchor = TooltipAnchor()
        anchor.view = window.contentView
        let presenter = HoverCardPresenter()
        defer {
            presenter.dismissAll()
            window.orderOut(nil)
        }

        let id = UUID()
        let presentationID = UUID()
        let dates = [Date().addingTimeInterval(3600), Date().addingTimeInterval(7200)]
        func show(_ expiries: [Date]) {
            presenter.present(
                id: id,
                presentationID: presentationID,
                anchor: anchor,
                treatment: .opaque,
                isPinned: { true },
                onHoverChange: { _ in },
                onForceDismiss: { XCTFail("Reset card was dismissed") },
                content: AnyView(RateLimitResetsDetail(count: expiries.count, expiries: expiries, claim: { _, _ in
                    XCTFail("Unexpected reset claim")
                    return .failed
                }))
            )
        }

        show(dates)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is HoverCardPanel && $0.isVisible })
        panel.updateConstraintsIfNeeded()
        let initialHeight = panel.frame.height
        XCTAssertLessThan(panel.contentMinSize.height, initialHeight)
        show([dates[1]])
        panel.updateConstraintsIfNeeded()
        XCTAssertLessThan(panel.frame.height, initialHeight)
        XCTAssertGreaterThan(panel.contentMaxSize.height, panel.frame.height)
        show(dates)
        XCTAssertEqual(panel.frame.height, initialHeight)
    }
}
