import AppKit
import XCTest
@testable import Runway

/// `PopoverKeyReader.keyTargetsPopover` decides whether a bare Esc/Return keyDown should drive the
/// menu-bar popover: only when the event's key window IS the panel. The panel (a non-activating key
/// window) reliably takes key focus on show, so a foreign key window — a tracking menu, the About
/// panel — or no key window at all is left alone rather than hijacked.
final class PopoverKeyReaderTests: XCTestCase {
    /// Distinct instances stand in for windows; `ObjectIdentifier` gives each a stable identity.
    private final class WindowStub {}

    func testNilKeyWindowIsNotPopover() {
        // No key window is NOT the popover's: with the panel reliably key on show, a bare key with no
        // key window belongs to nothing we should act on (so an open menu / About panel keeps its key).
        let popover = WindowStub()
        XCTAssertFalse(
            PopoverKeyReader.keyTargetsPopover(
                eventWindowID: nil,
                popoverWindowID: ObjectIdentifier(popover)
            )
        )
    }

    func testMatchingWindowTargetsPopover() {
        // The normal path: the popover is key, so the keyDown carries its window id.
        let popover = WindowStub()
        XCTAssertTrue(
            PopoverKeyReader.keyTargetsPopover(
                eventWindowID: ObjectIdentifier(popover),
                popoverWindowID: ObjectIdentifier(popover)
            )
        )
    }

    func testDifferentWindowDoesNotTargetPopover() {
        // A different non-nil window (e.g. an open NSMenu) owns the keyDown — leave it alone.
        let popover = WindowStub()
        let other = WindowStub()
        XCTAssertFalse(
            PopoverKeyReader.keyTargetsPopover(
                eventWindowID: ObjectIdentifier(other),
                popoverWindowID: ObjectIdentifier(popover)
            )
        )
    }

    func testCommandShortcutsMatchTypedCharacterAcrossKeyboardLayouts() throws {
        // QWERTZ: Z is at keyCode 16 (US Y), while keyCode 6 (US Z) types Y.
        let qwertzUndo = try XCTUnwrap(keyDown(characters: "z", modifiers: .command, keyCode: 16))
        XCTAssertEqual(PopoverKeyReader.Action(qwertzUndo), .undo)

        let qwertzY = try XCTUnwrap(keyDown(characters: "y", modifiers: .command, keyCode: 6))
        XCTAssertNil(PopoverKeyReader.Action(qwertzY))

        // AZERTY: comma is at keyCode 46 (US M), while keyCode 43 (US comma) types semicolon.
        let azertySettings = try XCTUnwrap(keyDown(characters: ",", modifiers: .command, keyCode: 46))
        XCTAssertEqual(PopoverKeyReader.Action(azertySettings), .settings)

        let azertySemicolon = try XCTUnwrap(keyDown(characters: ";", modifiers: .command, keyCode: 43))
        XCTAssertNil(PopoverKeyReader.Action(azertySemicolon))

        // Shift+Cmd+Z (redo) and bare z must not trigger undo.
        let redo = try XCTUnwrap(keyDown(characters: "Z", modifiers: [.command, .shift], keyCode: 6))
        XCTAssertNil(PopoverKeyReader.Action(redo))
        let bareZ = try XCTUnwrap(keyDown(characters: "z", modifiers: [], keyCode: 6))
        XCTAssertNil(PopoverKeyReader.Action(bareZ))

        // Caps Lock produces uppercase "Z" with .command only — still triggers undo.
        let capsUndo = try XCTUnwrap(keyDown(characters: "Z", modifiers: [.command, .capsLock], keyCode: 16))
        XCTAssertEqual(PopoverKeyReader.Action(capsUndo), .undo)

        // Esc and Return match by key code regardless of character.
        let esc = try XCTUnwrap(keyDown(characters: "\u{1B}", modifiers: [], keyCode: 53))
        XCTAssertEqual(PopoverKeyReader.Action(esc), .escape)
        let ret = try XCTUnwrap(keyDown(characters: "\r", modifiers: [], keyCode: 36))
        XCTAssertEqual(PopoverKeyReader.Action(ret), .return)
    }

    private func keyDown(characters: String, modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
    }
}
