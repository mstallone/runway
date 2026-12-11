import Darwin
import Dispatch
import Foundation
import Runway

@MainActor
final class WatchTUI {
    private enum Event: Sendable {
        case key(TerminalKey)
        case resize
        case tick
        case spinnerTick
        case refreshProgress(TerminalRefreshProgress)
        case refreshCompleted(warnings: [String], forced: Bool)
        case quit(exitCode: Int32)
    }

    private let colorMode: ColorMode
    private var session: TerminalDashboardSession
    private var displayMode: TerminalDisplayMode
    private var resetMode: TerminalResetMode
    private var expandedCardIDs: Set<String> = []
    private var expandAll: Bool
    private var selectedIndex: Int = 0
    private var scrollOffset: Int = 0
    private var lastCardRanges: [RenderedDashboard.CardRange] = []
    private var lastBodyBudget: Int = 0
    private var lastTotalBodyLines: Int = 0
    private var showInspect: Bool = false
    private var inspectScrollOffset: Int = 0
    private var inspectIsScrollable: Bool = false
    private var isRefreshing: Bool = false
    private var spinnerFrame: Int = 0
    private var refreshProgress: TerminalRefreshProgress?
    private var statusMessage: String?
    private let refreshOnStart: Bool
    private let initialForce: Bool
    private var lastAutoRefreshAt: Date = Date()
    private var refreshTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?

    init(
        initialSession: TerminalDashboardSession,
        colorMode: ColorMode,
        expandAll: Bool,
        refreshOnStart: Bool = false,
        initialForce: Bool = false
    ) {
        self.session = initialSession
        self.displayMode = initialSession.defaultDisplayMode
        self.resetMode = initialSession.defaultResetMode
        self.colorMode = colorMode
        self.expandAll = expandAll
        self.refreshOnStart = refreshOnStart
        self.initialForce = initialForce
        self.statusMessage = initialSession.warnings.first
    }

    func run() async -> Int32 {
        let guardTerminal = RawTerminalGuard()
        guardTerminal.enter()
        defer {
            refreshTask?.cancel()
            spinnerTask?.cancel()
            guardTerminal.restore()
        }

        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        let sources = Self.installSources(continuation: continuation)

        let clockTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { break }
                continuation.yield(.tick)
            }
        }

        defer {
            clockTask.cancel()
            spinnerTask?.cancel()
            sources.cancelAll()
            continuation.finish()
        }

        if refreshOnStart {
            startRefresh(forced: initialForce, initial: true, continuation: continuation)
        }
        renderCurrentFrame()

        for await event in stream {
            switch event {
            case .quit(let code):
                return code

            case .resize:
                renderCurrentFrame()

            case .spinnerTick:
                if isRefreshing {
                    spinnerFrame = (spinnerFrame + 1) % 10
                    renderCurrentFrame()
                }

            case .refreshProgress(let progress):
                if isRefreshing {
                    refreshProgress = progress
                    renderCurrentFrame()
                }

            case .tick:
                let now = Date()
                // Every 60s check the shared cache (refreshes automatically once 5-min TTL expires
                // or picks up fresh snapshots written by the menu-bar app).
                if !isRefreshing && now.timeIntervalSince(lastAutoRefreshAt) >= 60 {
                    lastAutoRefreshAt = now
                    startRefresh(forced: false, continuation: continuation)
                }
                renderCurrentFrame()

            case .refreshCompleted(let warnings, let forced):
                isRefreshing = false
                refreshProgress = nil
                spinnerTask?.cancel()
                spinnerTask = nil
                statusMessage = warnings.first
                if let first = warnings.first {
                    let kind = forced ? "manual" : "auto"
                    RunwayLogging.warn("runway --watch \(kind) refresh warning: \(first)")
                }
                renderCurrentFrame()

            case .key(let key):
                if handleKey(key, continuation: continuation) {
                    return 0
                }
                renderCurrentFrame()
            }
        }
        return 0
    }

    /// Returns `true` when the user requested exit.
    private func handleKey(_ key: TerminalKey, continuation: AsyncStream<Event>.Continuation) -> Bool {
        let cards = session.buildView(displayMode: displayMode, resetMode: resetMode).allCards
        let maxIndex = max(0, cards.count - 1)
        selectedIndex = min(selectedIndex, maxIndex)

        switch key {
        case .ctrlC, .char("q"), .char("Q"):
            return true

        case .escape:
            if showInspect {
                showInspect = false
                inspectScrollOffset = 0
                inspectIsScrollable = false
            } else {
                return true
            }

        case .up, .char("k"), .char("K"):
            let nextIndex = max(0, selectedIndex - 1)
            if nextIndex != selectedIndex {
                selectedIndex = nextIndex
                inspectScrollOffset = 0
            }
            statusMessage = nil

        case .down, .char("j"), .char("J"):
            let nextIndex = min(maxIndex, selectedIndex + 1)
            if nextIndex != selectedIndex {
                selectedIndex = nextIndex
                inspectScrollOffset = 0
            }
            statusMessage = nil

        case .ctrlD, .char("]"):
            stepScroll(direction: 1)

        case .ctrlU, .char("["):
            stepScroll(direction: -1)

        case .pageUp:
            let nextIndex = max(0, selectedIndex - 5)
            if nextIndex != selectedIndex {
                selectedIndex = nextIndex
                inspectScrollOffset = 0
            }

        case .pageDown:
            let nextIndex = min(maxIndex, selectedIndex + 5)
            if nextIndex != selectedIndex {
                selectedIndex = nextIndex
                inspectScrollOffset = 0
            }

        case .home, .char("g"):
            if selectedIndex != 0 {
                selectedIndex = 0
                inspectScrollOffset = 0
            }

        case .end, .char("G"):
            if selectedIndex != maxIndex {
                selectedIndex = maxIndex
                inspectScrollOffset = 0
            }

        case .enter, .space:
            guard selectedIndex < cards.count else { break }
            let card = cards[selectedIndex]
            if card.hasOnDemandContent {
                if expandAll {
                    expandAll = false
                    expandedCardIDs = Set(cards.map(\.id)).subtracting([card.id])
                } else if expandedCardIDs.contains(card.id) {
                    expandedCardIDs.remove(card.id)
                } else {
                    expandedCardIDs.insert(card.id)
                }
            }

        case .char("e"), .char("E"):
            expandAll.toggle()
            if !expandAll { expandedCardIDs.removeAll() }

        case .char("i"), .char("I"):
            showInspect.toggle()
            inspectScrollOffset = 0
            if !showInspect { inspectIsScrollable = false }

        case .char("m"), .char("M"):
            displayMode = displayMode.toggled

        case .char("t"), .char("T"):
            resetMode = resetMode.toggled

        case .char("r"), .char("R"):
            if !isRefreshing {
                statusMessage = nil
                startRefresh(forced: true, continuation: continuation)
            }

        default:
            break
        }
        return false
    }

    private func stepScroll(direction: Int) {
        if showInspect && inspectIsScrollable {
            inspectScrollOffset = max(0, inspectScrollOffset + direction * 3)
            return
        }
        let step = lastBodyBudget <= 4 ? max(1, lastBodyBudget) : max(4, lastBodyBudget / 2)
        let result = ViewportScroll.step(
            delta: direction * step,
            selectedIndex: selectedIndex,
            scrollOffset: scrollOffset,
            cardRanges: lastCardRanges,
            bodyBudget: lastBodyBudget,
            totalBodyLines: lastTotalBodyLines
        )
        if result.selectedIndex != selectedIndex {
            selectedIndex = result.selectedIndex
            inspectScrollOffset = 0
        }
        scrollOffset = result.scrollOffset
    }

    private func startRefresh(
        forced: Bool,
        initial: Bool = false,
        continuation: AsyncStream<Event>.Continuation
    ) {
        let initialTotal = initial ? session.pendingRefreshProviderIDs.count : 0
        refreshProgress = initialTotal > 1 ? TerminalRefreshProgress(completed: 0, total: initialTotal) : nil
        isRefreshing = true
        spinnerFrame = 0
        refreshTask?.cancel()
        spinnerTask?.cancel()
        // Run the spinner timer only while a refresh is actually in flight (zero idle wakeups).
        spinnerTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { break }
                continuation.yield(.spinnerTick)
            }
        }
        let activeSession = self.session
        refreshTask = Task { @MainActor in
            let warnings = initial
                ? await activeSession.performInitialRefresh(force: forced) { continuation.yield(.refreshProgress($0)) }
                : await activeSession.refresh(force: forced) { continuation.yield(.refreshProgress($0)) }
            guard !Task.isCancelled else { return }
            continuation.yield(.refreshCompleted(warnings: warnings, forced: forced))
        }
    }

    private func renderCurrentFrame() {
        let size = TerminalScreen.currentSize()
        let view = session.buildView(now: Date(), displayMode: displayMode, resetMode: resetMode)
        let cards = view.allCards
        selectedIndex = cards.isEmpty ? 0 : min(selectedIndex, cards.count - 1)
        let selectedCard = cards.isEmpty ? nil : cards[selectedIndex]

        let rendered = DashboardRenderer.render(
            view,
            options: DashboardRenderOptions(
                width: size.columns,
                colorMode: colorMode,
                expandedCardIDs: expandedCardIDs,
                expandAll: expandAll,
                selectedCardID: selectedCard?.id,
                interactive: true,
                isRefreshing: isRefreshing,
                spinnerFrame: spinnerFrame,
                refreshProgress: refreshProgress,
                statusMessage: statusMessage
            )
        )

        let inspectLines: [String]
        if showInspect, let selectedCard, size.rows >= 12 {
            let maxDrawerHeight = max(5, size.rows / 2)
            let drawer = InspectDrawerRenderer.renderDetailed(
                card: selectedCard,
                width: size.columns,
                maxHeight: maxDrawerHeight,
                colorMode: colorMode,
                scrollOffset: inspectScrollOffset
            )
            inspectLines = drawer.lines
            inspectScrollOffset = drawer.scrollOffset
            inspectIsScrollable = drawer.isScrollable
        } else {
            inspectLines = []
            inspectScrollOffset = 0
            inspectIsScrollable = false
        }

        let keybar = renderKeyBar(
            width: size.columns,
            selectedIndex: selectedIndex,
            totalCards: cards.count,
            palette: TerminalPalette(mode: colorMode)
        )

        let footerRows = (inspectLines.isEmpty ? 0 : inspectLines.count + 1) + 1
        let bodyBudget = max(0, size.rows - rendered.headerLines.count - footerRows)
        let selectedRange = selectedCard.flatMap { card in
            rendered.cardRanges.first { $0.cardID == card.id }
        }
        scrollOffset = ViewportScroll.adjust(
            scrollOffset: scrollOffset,
            selectedRange: selectedRange,
            bodyBudget: bodyBudget,
            totalBodyLines: rendered.bodyLines.count
        )
        lastCardRanges = rendered.cardRanges
        lastBodyBudget = bodyBudget
        lastTotalBodyLines = rendered.bodyLines.count

        let visibleBody: [String]
        if bodyBudget == 0 || rendered.bodyLines.isEmpty {
            visibleBody = []
        } else {
            let sliceEnd = min(rendered.bodyLines.count, scrollOffset + bodyBudget)
            visibleBody = Array(rendered.bodyLines[scrollOffset..<sliceEnd])
        }

        var frame: [String] = []
        frame.reserveCapacity(size.rows)
        frame.append(contentsOf: rendered.headerLines)
        frame.append(contentsOf: visibleBody)

        let desiredBeforeFooter = max(frame.count, size.rows - footerRows)
        while frame.count < desiredBeforeFooter {
            frame.append("")
        }
        if !inspectLines.isEmpty {
            frame.append("")
            frame.append(contentsOf: inspectLines)
        }
        frame.append(keybar)
        TerminalScreen.writeFrame(Array(frame.prefix(size.rows)))
    }

    private func renderKeyBar(
        width: Int,
        selectedIndex: Int,
        totalCards: Int,
        palette: TerminalPalette
    ) -> String {
        let boxWidth = max(1, min(width, 124))
        func bind(_ key: String, _ label: String) -> String {
            palette.styled(key, fg: TerminalPalette.sky, bold: true)
                + " "
                + palette.styled(label, fg: TerminalPalette.mutedText)
        }
        let leftParts = [
            bind("↑↓", "select"),
            bind("⏎", "expand"),
            bind("i", showInspect ? "hide" : "inspect"),
            bind("e", expandAll ? "collapse" : "all"),
            bind("m", displayMode.toggled.label),
            bind("t", resetMode.toggled.label),
            bind("r", "refresh"),
            bind("q", "quit")
        ]
        let left = " " + leftParts.joined(separator: palette.styled(" · ", fg: TerminalPalette.subtleRule))
        let right = totalCards > 0 ? palette.styled("\(selectedIndex + 1)/\(totalCards)", fg: TerminalPalette.dimText) + " " : ""
        return TextMetrics.joinLeftRight(left: left, right: right, width: boxWidth, minGap: 2, reset: palette.reset)
    }

    private struct EventSources {
        let stdin: DispatchSourceRead
        let winch: DispatchSourceSignal
        let int: DispatchSourceSignal
        let term: DispatchSourceSignal
        let hup: DispatchSourceSignal

        func cancelAll() {
            stdin.cancel()
            winch.cancel()
            int.cancel()
            term.cancel()
            hup.cancel()
        }
    }

    /// Created `nonisolated` so DispatchSource callbacks running on a global GCD queue never
    /// inherit `@MainActor` runtime isolation checks in Swift 6.
    private nonisolated static func installSources(
        continuation: AsyncStream<Event>.Continuation
    ) -> EventSources {
        let queue = DispatchQueue(label: "runway.cli.watch.events", qos: .userInteractive)
        // Serial queue guarantees single-threaded mutation of `parser` and `escapeFlushWorkItem`.
        var parser = KeySequenceParser()
        var escapeFlushWorkItem: DispatchWorkItem?

        let stdinSource = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
        stdinSource.setEventHandler {
            escapeFlushWorkItem?.cancel()
            escapeFlushWorkItem = nil
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count > 0 {
                let keys = parser.feed(Array(buffer.prefix(count)))
                for key in keys {
                    continuation.yield(.key(key))
                }
                if parser.hasPendingEscape {
                    let item = DispatchWorkItem {
                        if let esc = parser.flushPendingEscape() {
                            continuation.yield(.key(esc))
                        }
                    }
                    escapeFlushWorkItem = item
                    queue.asyncAfter(deadline: .now() + .milliseconds(35), execute: item)
                }
            } else if count == 0 {
                continuation.yield(.quit(exitCode: 0))
            } else if errno != EINTR && errno != EAGAIN {
                continuation.yield(.quit(exitCode: 0))
            }
        }
        stdinSource.setCancelHandler {
            escapeFlushWorkItem?.cancel()
            escapeFlushWorkItem = nil
        }
        stdinSource.resume()

        signal(SIGWINCH, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        let winchSource = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: queue)
        winchSource.setEventHandler { continuation.yield(.resize) }
        winchSource.resume()

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        intSource.setEventHandler { continuation.yield(.quit(exitCode: 0)) }
        intSource.resume()

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        termSource.setEventHandler { continuation.yield(.quit(exitCode: 143)) }
        termSource.resume()

        let hupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: queue)
        hupSource.setEventHandler { continuation.yield(.quit(exitCode: 129)) }
        hupSource.resume()

        return EventSources(stdin: stdinSource, winch: winchSource, int: intSource, term: termSource, hup: hupSource)
    }
}
