import AppKit
import SwiftUI
import XCTest
@testable import Runway

final class PopoverModalOverlayTests: XCTestCase {
    func testRenameModalIsOnlyValidOnDashboard() {
        let modal = PopoverModal.renameCard(cardID: "claude")
        XCTAssertTrue(modal.isValid(on: .dashboard, customizeProviderID: nil))
        XCTAssertFalse(modal.isValid(on: .customize, customizeProviderID: nil))
        XCTAssertFalse(modal.isValid(on: .customize, customizeProviderID: "claude"))
    }

    func testResetAllModalIsOnlyValidOnCustomizeList() {
        let modal = PopoverModal.resetAllCustomization
        XCTAssertFalse(modal.isValid(on: .dashboard, customizeProviderID: nil))
        XCTAssertTrue(modal.isValid(on: .customize, customizeProviderID: nil))
        XCTAssertFalse(modal.isValid(on: .customize, customizeProviderID: "claude"))
    }

    /// Verifies `PopoverModalOverlay` fills only its parent visual-panel frame rather than expanding
    /// to fill the taller fixed-height window that hosts it (the visual panel sits top-aligned inside
    /// `MenuBarPanel`).
    @MainActor
    func testOverlayMatchesVisualPanelHeightNotWindowHeight() {
        let windowHeight: CGFloat = 900
        let visualHeight: CGFloat = 460
        var measuredOverlaySize: CGSize = .zero

        let root = Color.clear
            .frame(width: PanelHeightController.panelWidth, height: visualHeight, alignment: .top)
            .overlay {
                PopoverModalOverlay(
                    modal: .renameCard(cardID: "claude"),
                    renameDraft: .constant("Work"),
                    onConfirmRename: { _ in },
                    onConfirmResetAll: {},
                    onCancel: {}
                )
                .background(
                    GeometryReader { proxy in
                        Color.clear.onAppear { measuredOverlaySize = proxy.size }
                    }
                )
            }
            .frame(maxHeight: .infinity, alignment: .top)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: PanelHeightController.panelWidth, height: windowHeight)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(measuredOverlaySize.width, PanelHeightController.panelWidth, accuracy: 0.5)
        XCTAssertEqual(measuredOverlaySize.height, visualHeight, accuracy: 0.5)
        XCTAssertLessThan(measuredOverlaySize.height, windowHeight)
    }

    /// Both modals must stay compact enough to fit inside the popover's minimum visual height
    /// (`PanelGeometry.minimumHeight`) without clipping.
    @MainActor
    func testModalCardsFitWithinMinimumPanelHeight() {
        let renameHost = NSHostingView(
            rootView: PopoverModalOverlay(
                modal: .renameCard(cardID: "claude"),
                renameDraft: .constant(""),
                onConfirmRename: { _ in },
                onConfirmResetAll: {},
                onCancel: {}
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: PanelHeightController.panelWidth)
        )
        renameHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(
            renameHost.fittingSize.height,
            PanelGeometry.minimumHeight,
            "Rename modal should fit inside the 200pt minimum visual panel height"
        )

        let resetHost = NSHostingView(
            rootView: PopoverModalOverlay(
                modal: .resetAllCustomization,
                renameDraft: .constant(""),
                onConfirmRename: { _ in },
                onConfirmResetAll: {},
                onCancel: {}
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: PanelHeightController.panelWidth)
        )
        resetHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(
            resetHost.fittingSize.height,
            PanelGeometry.minimumHeight,
            "Reset All modal should fit inside the 200pt minimum visual panel height"
        )
    }
}
