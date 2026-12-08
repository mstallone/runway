import AppKit
import SwiftUI
import XCTest
import os
@testable import Runway

@MainActor
final class UIStateMachineTests: XCTestCase {
    private func makeDefaults(_ suffix: String) -> UserDefaults {
        let suite = "runway.tests.uistatemachine.\(suffix).\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: - HoverTooltip (#1, #11)

    func testTooltipPresenterIgnoresHiddenWindowAndBumpsDismissGeneration() async throws {
        let presenter = TooltipPresenter(revealDelay: .milliseconds(20))
        let anchor = TooltipAnchor()
        let hiddenWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        hiddenWindow.contentView?.addSubview(view)
        anchor.view = view
        XCTAssertFalse(hiddenWindow.isVisible)

        let id = UUID()
        presenter.enter(id: id, content: .text("Phantom"), depth: 1, anchor: anchor)
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertNil(presenter.shownID, "a hidden host window must never show a floating tooltip")
        XCTAssertFalse(presenter.isPanelVisible)

        let before = presenter.dismissGeneration
        presenter.dismissAll()
        XCTAssertEqual(presenter.dismissGeneration, before &+ 1)
    }

    func testTooltipPresenterServesUpdatedContentAfterDwellUpdate() async throws {
        let presenter = TooltipPresenter(revealDelay: .milliseconds(40))
        let anchor = TooltipAnchor()
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 120, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        window.contentView?.addSubview(view)
        window.orderFront(nil)
        defer {
            presenter.dismissAll()
            window.orderOut(nil)
        }
        anchor.view = view

        let id = UUID()
        presenter.enter(id: id, content: .text("First"), depth: 1, anchor: anchor)
        presenter.enter(id: id, content: .text("Updated"), depth: 1, anchor: anchor)

        let shown = await waitUntil { presenter.shownID == id }
        XCTAssertTrue(shown, "tooltip should reveal after the dwell period")
        XCTAssertEqual(presenter.shownContent, .text("Updated"))
    }

    // MARK: - SettingsWindowController (#3, #9)

    func testSettingsWindowCloseThenImmediateReopenBuildsFreshWindowAndReleasesHold() async throws {
        let defaults = makeDefaults("settings-reopen")
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        let coordinator = ActivationPolicyCoordinator(
            activationPolicy: { currentPolicy },
            setActivationPolicy: { currentPolicy = $0; return true },
            activate: { _ in }
        )
        let controller = SettingsWindowController(defaults: defaults, activation: coordinator) { _, _ in
            AnyView(EmptyView())
        }
        defer { controller.currentWindow?.close() }

        controller.show()
        let firstWindow = try XCTUnwrap(controller.currentWindow)
        XCTAssertEqual(currentPolicy, .regular)

        // Close and reopen before the deferred teardown Task from the first close runs.
        firstWindow.close()
        controller.show()
        let secondWindow = try XCTUnwrap(controller.currentWindow)
        XCTAssertTrue(firstWindow !== secondWindow)

        // Let the first window's deferred detach Task execute.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(controller.currentWindow === secondWindow)
        XCTAssertNotNil(secondWindow.toolbar)
        XCTAssertNotNil(secondWindow.contentViewController)
        XCTAssertTrue(secondWindow.delegate === controller)

        secondWindow.close()
        XCTAssertNil(controller.currentWindow)
        XCTAssertEqual(currentPolicy, .accessory)
    }

    func testSettingsWindowIgnoresStalePaneHeightTaskAfterPaneSwitch() async throws {
        let defaults = makeDefaults("settings-stale-pane")
        defaults.set(300.0, forKey: "runway.settings.height.appearance")
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        let coordinator = ActivationPolicyCoordinator(
            activationPolicy: { currentPolicy },
            setActivationPolicy: { currentPolicy = $0; return true },
            activate: { _ in }
        )
        let controller = SettingsWindowController(defaults: defaults, activation: coordinator) { _, _ in
            AnyView(EmptyView())
        }
        defer { controller.currentWindow?.close() }

        controller.show()
        _ = try XCTUnwrap(controller.currentWindow)

        // Queue a deferred height resize for `.general` (520pt), then immediately switch to `.appearance` (300pt).
        controller.paneContentHeightChanged(.general, 520)
        controller.selectPane(.appearance)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(controller.targetContentHeight, 300, accuracy: 0.5, "stale height task from previous pane must not resize the active pane")
    }

    // MARK: - MemoryWindowController & MemoryEditorState (#4)

    func testMemoryWindowCloseThenImmediateReopenPreservesNewWindowAndEditorOwner() async throws {
        let defaults = makeDefaults("memory-reopen")
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        let coordinator = ActivationPolicyCoordinator(
            activationPolicy: { currentPolicy },
            setActivationPolicy: { currentPolicy = $0; return true },
            activate: { _ in }
        )
        let accounts = ProviderAccountsStore(defaults: defaults)
        let emptyFiles = FakeMemoryFiles([:])
        let emptyScanner = MemoryInventoryScanner(
            environment: FakeEnvironment(),
            files: emptyFiles,
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") },
            listSubdirectories: { _ in [] },
            listFiles: { _ in [] },
            slugDecoder: ProjectSlugDecoder(directoryExists: { _ in false }),
            timeBudget: 1.0
        )
        let controller = MemoryWindowController(
            accounts: accounts,
            activation: coordinator,
            makeStore: { MemoryStore(files: emptyFiles, scanner: emptyScanner) }
        )
        defer {
            controller.close()
            MemoryEditorState.shared.reset()
        }

        controller.show()
        let firstWindow = try XCTUnwrap(controller.currentWindow)
        XCTAssertEqual(currentPolicy, .regular)

        firstWindow.close()
        controller.show()
        let secondWindow = try XCTUnwrap(controller.currentWindow)
        XCTAssertTrue(firstWindow !== secondWindow)

        // Claim editor state for a simulated live editor in the second window.
        let newOwner = UUID()
        let oldOwner = UUID()
        MemoryEditorState.shared.claim(
            owner: newOwner,
            saveDirtyDocument: {},
            recheckExternalChange: {},
            discardBufferAndReload: {}
        )
        MemoryEditorState.shared.setDirty(true, owner: newOwner)
        // A late `onDisappear` from an earlier window's editor must not clear the new owner.
        MemoryEditorState.shared.reset(ifOwner: oldOwner)
        XCTAssertTrue(MemoryEditorState.shared.isDirty)
        XCTAssertNotNil(MemoryEditorState.shared.saveDirtyDocument)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(controller.currentWindow === secondWindow)
        XCTAssertNotNil(secondWindow.contentViewController)
        XCTAssertNotNil(controller.currentStore)
        XCTAssertTrue(secondWindow.delegate === controller)

        secondWindow.close()
        XCTAssertNil(controller.currentWindow)
        XCTAssertEqual(currentPolicy, .accessory)
        XCTAssertFalse(MemoryEditorState.shared.isDirty)
    }

    // MARK: - PanelOutsideClickMonitor (#6)

    func testOutsideClickMonitorIgnoresStaleSessionClicks() {
        let panel = MenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }

        var dismissCount = 0
        let monitor = PanelOutsideClickMonitor(
            panel: panel,
            statusItem: statusItem,
            isMorphing: { false },
            visualHeight: { 400 },
            onInsidePanelClick: {},
            onDismiss: { dismissCount += 1 }
        )

        monitor.start()
        let firstSession = monitor.sessionID
        monitor.stop()
        monitor.handleClick(
            sessionID: firstSession,
            windowID: nil,
            windowTypeName: nil,
            screenPoint: NSPoint(x: 9000, y: 9000)
        )
        XCTAssertEqual(dismissCount, 0)

        monitor.start()
        monitor.handleClick(
            sessionID: firstSession,
            windowID: nil,
            windowTypeName: nil,
            screenPoint: NSPoint(x: 9000, y: 9000)
        )
        XCTAssertEqual(dismissCount, 0, "stale session click must not dismiss the reopened session")

        // Positive control: a click tagged with the active session dismisses once.
        monitor.handleClick(
            sessionID: monitor.sessionID,
            windowID: nil,
            windowTypeName: nil,
            screenPoint: NSPoint(x: 9000, y: 9000)
        )
        XCTAssertEqual(dismissCount, 1)
        monitor.stop()
    }

    func testOutsideClickMonitorKeepsOverlappingHoverCardOpenWithoutFiringInsidePanelClick() {
        let panel = MenuBarPanel(
            contentRect: NSRect(x: 100, y: 100, width: 320, height: 400),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }

        var insidePanelClicks = 0
        var dismissCount = 0
        let monitor = PanelOutsideClickMonitor(
            panel: panel,
            statusItem: statusItem,
            isMorphing: { false },
            visualHeight: { 400 },
            onInsidePanelClick: { insidePanelClicks += 1 },
            onDismiss: { dismissCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        let hoverCard = HoverCardPanel(
            contentRect: NSRect(x: 120, y: 200, width: 260, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hoverCard.isReleasedWhenClosed = false

        // Click inside `HoverCardPanel` even when its frame overlaps `MenuBarPanel`: must neither
        // dismiss the menu-bar panel nor trigger `onInsidePanelClick` (which dismisses hover cards).
        monitor.handleClick(
            sessionID: monitor.sessionID,
            windowID: ObjectIdentifier(hoverCard),
            windowTypeName: String(describing: type(of: hoverCard)),
            screenPoint: NSPoint(x: 200, y: 260)
        )
        XCTAssertEqual(dismissCount, 0)
        XCTAssertEqual(insidePanelClicks, 0)

        // Click directly inside `MenuBarPanel`: keeps panel open and notifies `onInsidePanelClick`.
        monitor.handleClick(
            sessionID: monitor.sessionID,
            windowID: ObjectIdentifier(panel),
            windowTypeName: String(describing: type(of: panel)),
            screenPoint: NSPoint(x: 200, y: 260)
        )
        XCTAssertEqual(dismissCount, 0)
        XCTAssertEqual(insidePanelClicks, 1)
    }

    func testHoverCardPlacementClampsAndPreservesSideDuringResize() {
        let visible = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let anchor = NSRect(x: 920, y: 740, width: 60, height: 20)
        // Too close to the top edge to fit above -> flips below and clamps horizontally into visibleFrame.
        let initial = HoverCardPresenter.frame(
            for: CGSize(width: 260, height: 120),
            anchor: anchor,
            preferredPlacement: nil,
            visibleFrame: visible
        )
        XCTAssertEqual(initial.placement, .below)
        XCTAssertEqual(initial.frame.maxX, visible.maxX)
        XCTAssertEqual(initial.frame.maxY, anchor.minY - HoverDetailMetrics.anchorGap)

        // Expanding while pinned below keeps the top edge anchored instead of flipping above.
        let resized = HoverCardPresenter.frame(
            for: CGSize(width: 260, height: 180),
            anchor: anchor,
            preferredPlacement: initial.placement,
            visibleFrame: visible
        )
        XCTAssertEqual(resized.placement, .below)
        XCTAssertEqual(resized.frame.maxY, initial.frame.maxY)
    }

    func testHoverPopoverStateBumpsPresentationIDOnReopenOnly() {
        let state = HoverPopoverState(revealDelay: .milliseconds(1), hideGrace: .milliseconds(1))
        let initial = state.presentationID
        state.isPresented = true
        let firstOpen = state.presentationID
        XCTAssertNotEqual(firstOpen, initial)

        // Re-setting true while already open must keep the same presentationID (preserves in-card state).
        state.isPresented = true
        XCTAssertEqual(state.presentationID, firstOpen)

        state.dismiss()
        state.isPresented = true
        XCTAssertNotEqual(state.presentationID, firstOpen, "reopening mints a fresh presentationID")
    }

    func testPinnedHoverCardRefusesTakeoverByAnotherHoverCard() {
        let presenter = HoverCardPresenter()
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 10, y: 10, width: 60, height: 20))
        window.contentView?.addSubview(anchorView)
        window.orderFront(nil)
        defer {
            presenter.dismissAll()
            window.orderOut(nil)
        }
        let anchor = TooltipAnchor()
        anchor.view = anchorView

        let pinnedID = UUID()
        var pinnedForceDismissed = false
        presenter.present(
            id: pinnedID,
            presentationID: UUID(),
            anchor: anchor,
            treatment: .opaque,
            isPinned: { true },
            onHoverChange: { _ in },
            onForceDismiss: { pinnedForceDismissed = true },
            content: AnyView(Text("Pinned").frame(width: 120, height: 40))
        )
        XCTAssertEqual(presenter.shownID, pinnedID)
        XCTAssertTrue(presenter.isPanelVisible)

        // Another hover card trying to open while the first is pinned must be refused cleanly.
        let rivalID = UUID()
        var rivalForceDismissed = false
        presenter.present(
            id: rivalID,
            presentationID: UUID(),
            anchor: anchor,
            treatment: .opaque,
            isPinned: { false },
            onHoverChange: { _ in },
            onForceDismiss: { rivalForceDismissed = true },
            content: AnyView(Text("Rival").frame(width: 120, height: 40))
        )
        XCTAssertEqual(presenter.shownID, pinnedID)
        XCTAssertFalse(pinnedForceDismissed)
        XCTAssertTrue(rivalForceDismissed)
    }

    func testZeroSizeHoverCardTearsDownInsteadOfLeavingInvisiblePanel() {
        let presenter = HoverCardPresenter()
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 10, y: 10, width: 60, height: 20))
        window.contentView?.addSubview(anchorView)
        window.orderFront(nil)
        defer {
            presenter.dismissAll()
            window.orderOut(nil)
        }
        let anchor = TooltipAnchor()
        anchor.view = anchorView

        let id = UUID()
        let presentationID = UUID()
        var forceDismissed = false
        presenter.present(
            id: id,
            presentationID: presentationID,
            anchor: anchor,
            treatment: .opaque,
            isPinned: { false },
            onHoverChange: { _ in },
            onForceDismiss: { forceDismissed = true },
            content: AnyView(Text("Visible").frame(width: 120, height: 40))
        )
        XCTAssertTrue(presenter.isPanelVisible)

        // Updating to empty content must hide the panel and dismiss the owning state.
        presenter.present(
            id: id,
            presentationID: presentationID,
            anchor: anchor,
            treatment: .opaque,
            isPinned: { false },
            onHoverChange: { _ in },
            onForceDismiss: { forceDismissed = true },
            content: AnyView(EmptyView())
        )
        XCTAssertFalse(presenter.isPanelVisible)
        XCTAssertNil(presenter.shownID)
        XCTAssertTrue(forceDismissed)
    }

    func testTileDetailAccessibilityHintOmitsDuplicateTitle() {
        let detail = WidgetData.TileDetail(
            title: "Weekly",
            status: .init(label: "On Pace", severity: .normal),
            rows: [.init(label: "Projected", value: "~40% left")],
            note: nil
        )
        let hint = TooltipContent.detail(detail).accessibilityHint
        XCTAssertFalse(hint.contains("Weekly"), "tile label already announces the metric title")
        XCTAssertEqual(hint, "On Pace, Projected ~40% left")
    }

    func testMenuBarPanelRestoresWindowLevelIfAppKitResetsIt() {
        let panel = LevelResettingMenuBarPanel(
            contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        defer { panel.orderOut(nil) }

        panel.makeKeyAndOrderFront(nil)

        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.didResetLevel)
        XCTAssertEqual(panel.level, .popUpMenu)
    }

    // MARK: - MemoryStore concurrent reload (#10)

    func testConcurrentMemoryStoreReloadDiscardsStaleScanAndWaitsForLatest() async throws {
        let firstStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseFirst = DispatchSemaphore(value: 0)
        let callCounter = OSAllocatedUnfairLock(initialState: 0)
        let home = "/Users/dev"
        let memoryDir = "\(home)/.claude/projects/-Users-dev-proj/memory"
        let subdirectories = [
            "\(home)/.claude",
            "\(home)/.claude/projects/-Users-dev-proj",
        ]

        let fakeFiles = FakeMemoryFiles([
            "\(home)/.claude/CLAUDE.md": "instructions",
            "\(memoryDir)/MEMORY.md": "- [Fact Latest](latest.md)\n- [Fact Old](old.md)\n",
            "\(memoryDir)/latest.md": "---\nname: Fact Latest\ndescription: latest\n---\nbody",
            "\(memoryDir)/old.md": "---\nname: Fact Old\ndescription: old\n---\nbody",
        ])
        let scanner = MemoryInventoryScanner(
            environment: FakeEnvironment(),
            files: fakeFiles,
            homeDirectory: { URL(fileURLWithPath: home) },
            listSubdirectories: { url in
                subdirectories
                    .map { URL(fileURLWithPath: $0) }
                    .filter { $0.deletingLastPathComponent().path == url.path }
            },
            listFiles: { url in
                guard url.path == memoryDir else { return [] }
                let call = callCounter.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    firstStarted.withLock { $0 = true }
                    _ = releaseFirst.wait(timeout: .now() + 5)
                    return [
                        URL(fileURLWithPath: "\(memoryDir)/MEMORY.md"),
                        URL(fileURLWithPath: "\(memoryDir)/old.md"),
                    ]
                }
                return [
                    URL(fileURLWithPath: "\(memoryDir)/MEMORY.md"),
                    URL(fileURLWithPath: "\(memoryDir)/latest.md"),
                ]
            },
            slugDecoder: ProjectSlugDecoder(directoryExists: { _ in false }),
            timeBudget: 5.0
        )

        let store = MemoryStore(files: fakeFiles, scanner: scanner)
        let firstTask = Task { await store.reload() }
        let reachedListFiles = await waitUntil { firstStarted.withLock { $0 } }
        XCTAssertTrue(reachedListFiles, "first reload should reach listFiles")

        // Second reload completes while the first is still blocked.
        await store.reload()
        XCTAssertFalse(store.isLoading)
        let docsAfterSecond = store.sources.flatMap(\.allDocuments).map(\.title)
        XCTAssertTrue(docsAfterSecond.contains("Fact Latest"))
        XCTAssertFalse(docsAfterSecond.contains("Fact Old"))

        // Release the slower first reload; it must not clobber the newer sources.
        releaseFirst.signal()
        await firstTask.value

        let docsAfterFirstReturns = store.sources.flatMap(\.allDocuments).map(\.title)
        XCTAssertTrue(docsAfterFirstReturns.contains("Fact Latest"))
        XCTAssertFalse(docsAfterFirstReturns.contains("Fact Old"))
    }

    // MARK: - LayoutStore pin limit notice close clear (#12)

    func testClearPinLimitNoticeClearsActiveNotice() throws {
        let defaults = makeDefaults("pin-notice")
        let layout = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        let claudeIDs = WidgetRegistry.mock.descriptors(for: "claude").map(\.id)
        for id in claudeIDs.prefix(LayoutStore.maxPinsPerProvider) {
            layout.setPinned(true, for: id)
        }
        let extraID = try XCTUnwrap(claudeIDs.dropFirst(LayoutStore.maxPinsPerProvider).first)
        layout.notePinDenied(extraID, matching: { _ in true })
        XCTAssertNotNil(layout.pinLimitNotice)

        layout.clearPinLimitNotice()
        XCTAssertNil(layout.pinLimitNotice)
    }
}

private final class LevelResettingMenuBarPanel: MenuBarPanel {
    private(set) var didResetLevel = false

    override var canBecomeKey: Bool { false }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        guard place == .above else { return }
        level = .normal
        didResetLevel = true
    }
}

private final class FakeMemoryFiles: TextFileAccessing, @unchecked Sendable {
    var files: [String: String]
    init(_ files: [String: String]) { self.files = files }
    func exists(_ path: String) -> Bool { files[path] != nil }
    func readText(_ path: String) throws -> String { files[path] ?? "" }
    func readTextIfPresent(_ path: String) throws -> String? { files[path] }
    func writeText(_ path: String, _ text: String) throws { files[path] = text }
    func remove(_ path: String) throws { files.removeValue(forKey: path) }
    func writeTextPreservingMode(_ path: String, _ text: String) throws { files[path] = text }
}
