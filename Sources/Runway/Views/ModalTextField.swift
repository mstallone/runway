import AppKit
import SwiftUI

/// Narrow AppKit `NSTextField` bridge for the popover's in-panel Rename modal.
///
/// SwiftUI's `TextField` with `.roundedBorder` + `.controlSize(.large)` leaves `usesSingleLineMode`
/// false and its field editor vertically resizable (`isVerticallyResizable = true`), which causes
/// the text to jitter vertically during horizontal mouse drag-selection on macOS 26/27. Wrapping
/// `NSTextField` directly with true single-line mode, locked field-editor vertical bounds, and a
/// fixed `sizeThatFits` height keeps horizontal drag-selection rock steady while also handling
/// deterministic initial focus and Return/Esc commands inside the non-activating `MenuBarPanel`.
struct ModalTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> SingleLineField {
        let field = SingleLineField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.stringValue = text
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: SingleLineField, context: Context) {
        context.coordinator.parent = self
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
            nsView.setAccessibilityLabel(placeholder)
        }
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SingleLineField, context: Context) -> CGSize? {
        let height = nsView.intrinsicContentSize.height
        return CGSize(
            width: proposal.width ?? nsView.intrinsicContentSize.width,
            height: height
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ModalTextField

        init(_ parent: ModalTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                guard !textView.hasMarkedText() else { return false }
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }

    final class SingleLineField: NSTextField {
        private var hasClaimedInitialFocus = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configure()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func configure() {
            isBordered = true
            isBezeled = true
            bezelStyle = .roundedBezel
            isEditable = true
            isSelectable = true
            // Set lineBreakMode BEFORE `isScrollable` / `usesSingleLineMode`: assigning a
            // truncating lineBreakMode afterwards resets `cell.isScrollable` to `false` in AppKit.
            lineBreakMode = .byClipping
            cell?.wraps = false
            cell?.isScrollable = true
            usesSingleLineMode = true
            controlSize = .large
            font = .systemFont(ofSize: NSFont.systemFontSize)
            focusRingType = .default
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            setContentHuggingPriority(.required, for: .vertical)
            setContentCompressionResistancePriority(.required, for: .vertical)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !hasClaimedInitialFocus else { return }
            hasClaimedInitialFocus = true
            // Defer one main-actor turn so a closing right-click NSMenu finishes returning key
            // focus to `MenuBarPanel` before this field claims first responder.
            Task { @MainActor [weak self] in
                self?.claimInitialFocus()
            }
        }

        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became {
                lockFieldEditorVerticalBounds()
            }
            return became
        }

        override func selectText(_ sender: Any?) {
            super.selectText(sender)
            lockFieldEditorVerticalBounds()
        }

        private func claimInitialFocus() {
            guard let window, window.isVisible else { return }
            window.makeFirstResponder(self)
        }

        /// Prevents AppKit's shared field editor from resizing or scrolling vertically when the user
        /// drags horizontally across text to highlight it.
        func lockFieldEditorVerticalBounds() {
            guard let editor = currentEditor() as? NSTextView else { return }
            editor.isVerticallyResizable = false
            editor.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: editor.frame.height
            )
        }
    }
}
