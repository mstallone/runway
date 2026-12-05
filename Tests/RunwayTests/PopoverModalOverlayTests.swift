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

    @MainActor
    func testModalTextFieldLocksSingleLineAndFieldEditorVerticalBounds() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let field = ModalTextField.SingleLineField()
        field.stringValue = "Claude — user@example.com (Long Organization Name)"
        field.frame = NSRect(x: 20, y: 20, width: 224, height: field.intrinsicContentSize.height)
        window.contentView?.addSubview(field)

        XCTAssertTrue(field.usesSingleLineMode)
        XCTAssertEqual(field.cell?.wraps, false)
        XCTAssertEqual(field.cell?.isScrollable, true)

        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertFalse(
            editor.isVerticallyResizable,
            "Field editor must not resize vertically during horizontal drag-selection"
        )
        XCTAssertEqual(editor.maxSize.height, editor.frame.height, accuracy: 0.5)
    }

    @MainActor
    func testModalTextFieldCoordinatorHandlesSubmitCancelAndTextChanges() {
        var text = "Initial"
        var submitted = 0
        var cancelled = 0
        let binding = Binding(get: { text }, set: { text = $0 })
        let representable = ModalTextField(
            placeholder: "Name",
            text: binding,
            onSubmit: { submitted += 1 },
            onCancel: { cancelled += 1 }
        )
        let coordinator = representable.makeCoordinator()
        let field = ModalTextField.SingleLineField()
        let textView = NSTextView()

        field.stringValue = "Updated"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(text, "Updated")

        XCTAssertTrue(coordinator.control(field, textView: textView, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(submitted, 1)

        XCTAssertTrue(coordinator.control(field, textView: textView, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(cancelled, 1)

        XCTAssertFalse(coordinator.control(field, textView: textView, doCommandBy: #selector(NSResponder.moveLeft(_:))))
    }
}
