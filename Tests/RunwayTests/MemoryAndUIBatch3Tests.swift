import AppKit
import XCTest
@testable import Runway

final class MemoryAndUIBatch3Tests: XCTestCase {
    func testScannerFollowsSymlinkedHomeProjectAndFactFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("runway-symlink-mem-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let dotfiles = root.appendingPathComponent("dotfiles", isDirectory: true)
        let realClaude = dotfiles.appendingPathComponent("claude", isDirectory: true)
        let realProject = dotfiles.appendingPathComponent("proj-alpha", isDirectory: true)
        let realMemory = realProject.appendingPathComponent("memory", isDirectory: true)
        let realFact = dotfiles.appendingPathComponent("shared_fact.md")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realClaude.appendingPathComponent("projects", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realMemory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "# Instructions\n".write(to: realClaude.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        try "---\nname: Symlinked Fact\ndescription: from dotfiles\n---\nBody\n"
            .write(to: realFact, atomically: true, encoding: .utf8)

        // Symlinked home (~/.claude -> dotfiles/claude), symlinked project dir, and symlinked .md fact.
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude"), withDestinationURL: realClaude)
        try FileManager.default.createSymbolicLink(
            at: realClaude.appendingPathComponent("projects/-Users-dev-alpha"),
            withDestinationURL: realProject
        )
        try FileManager.default.createSymbolicLink(
            at: realMemory.appendingPathComponent("linked_fact.md"),
            withDestinationURL: realFact
        )

        let scanner = MemoryInventoryScanner(
            environment: FakeEnvironment([:]),
            homeDirectory: { home }
        )
        let (sources, _) = scanner.scan()
        let claude = try XCTUnwrap(sources.first { $0.id.hasPrefix("claude:") })
        XCTAssertEqual(claude.status, .ready)
        XCTAssertNotNil(claude.instructions)
        let project = try XCTUnwrap(claude.projects.first)
        XCTAssertEqual(project.facts.map(\.title), ["Symlinked Fact"])
    }

    @MainActor
    func testRateLimitResetsFilteredExpiriesPreservesTwinExpiriesAfterSingleClaim() {
        let sameDate = Date(timeIntervalSince1970: 1_780_000_000)
        let laterDate = sameDate.addingTimeInterval(3600)
        let all = [sameDate, sameDate, laterDate]

        // Claiming one of two credits sharing `sameDate` caps `sameDate` to 1, leaving its twin visible.
        let remaining = RateLimitResetsDetail.filteredExpiries(all, caps: [sameDate: 1])
        XCTAssertEqual(remaining, [sameDate, laterDate])

        // Claiming the second twin caps `sameDate` to 0, leaving only `laterDate`.
        let afterSecond = RateLimitResetsDetail.filteredExpiries(all, caps: [sameDate: 0])
        XCTAssertEqual(afterSecond, [laterDate])
    }

    @MainActor
    func testMemoryAndSettingsWindowsHandleCommandWInPerformKeyEquivalent() throws {
        func keyEvent(_ chars: String, modifiers: NSEvent.ModifierFlags, window: NSWindow) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: 13
            ))
        }

        let settingsWindow = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        let settingsClosed = expectation(forNotification: NSWindow.willCloseNotification, object: settingsWindow)
        XCTAssertFalse(try settingsWindow.performKeyEquivalent(with: keyEvent("w", modifiers: [.command, .shift], window: settingsWindow)))
        XCTAssertTrue(try settingsWindow.performKeyEquivalent(with: keyEvent("w", modifiers: [.command, .capsLock], window: settingsWindow)))

        let memoryWindow = MemoryWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        memoryWindow.isReleasedWhenClosed = false
        let memoryClosed = expectation(forNotification: NSWindow.willCloseNotification, object: memoryWindow)
        XCTAssertFalse(try memoryWindow.performKeyEquivalent(with: keyEvent("w", modifiers: [.command, .shift], window: memoryWindow)))
        XCTAssertTrue(try memoryWindow.performKeyEquivalent(with: keyEvent("w", modifiers: [.command], window: memoryWindow)))

        let memoryCapsQuitWindow = MemoryWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        memoryCapsQuitWindow.isReleasedWhenClosed = false
        let memoryCapsClosed = expectation(forNotification: NSWindow.willCloseNotification, object: memoryCapsQuitWindow)
        XCTAssertTrue(try memoryCapsQuitWindow.performKeyEquivalent(with: keyEvent("q", modifiers: [.command, .capsLock], window: memoryCapsQuitWindow)))

        wait(for: [settingsClosed, memoryClosed, memoryCapsClosed], timeout: 1)
    }
}
