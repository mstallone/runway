import Darwin
import Foundation
import Runway

/// Async-signal-safe C handler installed while `TerminalLoadingSpinner` is active: clears the
/// transient spinner line on stderr and re-raises the signal with its reset default disposition
/// so wrapping shell loops observe a real signal termination and child processes never inherit `SIG_IGN`.
private func clearSpinnerLineAndReraise(_ sig: Int32) {
    var seq: (UInt8, UInt8, UInt8, UInt8, UInt8) = (0x0D, 0x1B, 0x5B, 0x32, 0x4B) // "\r\u{1B}[2K"
    _ = Darwin.write(STDERR_FILENO, &seq, 5)
    _ = Darwin.kill(Darwin.getpid(), sig)
}

/// Formats and drives the transient single-line loading indicator shown on interactive TTY
/// one-shot invocations when cached provider data is missing, stale, or bypassed via `--force`.
enum LoadingIndicator {
    static let spinnerGlyphs = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// Pure formatter tested independently of live terminal I/O.
    static func formatLine(
        frame: Int,
        pendingTitles: [String],
        progress: TerminalRefreshProgress?,
        cachedLatestRefreshAt: Date?,
        now: Date = Date(),
        width: Int,
        colorMode: ColorMode
    ) -> String {
        let palette = TerminalPalette(mode: colorMode)
        let glyph = spinnerGlyphs[abs(frame) % spinnerGlyphs.count]
        let total = max(progress?.total ?? 0, pendingTitles.count)
        let completed = min(progress?.completed ?? 0, total)

        let action: String
        if total == 1, let onlyTitle = pendingTitles.first, !onlyTitle.isEmpty {
            action = "Refreshing \(onlyTitle)…"
        } else if total > 1 {
            action = "Refreshing \(total) providers (\(completed)/\(total))…"
        } else {
            action = "Refreshing…"
        }

        let styledSpinner = palette.styled(glyph, fg: TerminalPalette.sky, bold: true)
        let styledAction = palette.styled(action, fg: TerminalPalette.lightText)
        let base = "\(styledSpinner) \(styledAction)"

        guard let latest = cachedLatestRefreshAt else {
            return TextMetrics.truncateANSI(base, to: max(1, width), reset: palette.reset)
        }
        let age = DashboardRenderer.formatAge(from: latest, to: now)
        let sep = palette.styled(" · ", fg: TerminalPalette.subtleRule)
        let ageText = palette.styled("Last updated \(age)", fg: TerminalPalette.dimText)
        let full = base + sep + ageText
        if TextMetrics.visibleWidth(full) <= width {
            return full
        }
        return TextMetrics.truncateANSI(base, to: max(1, width), reset: palette.reset)
    }

    static var isSupportedOnStderr: Bool {
        guard isatty(STDERR_FILENO) != 0 else { return false }
        let term = ProcessInfo.processInfo.environment["TERM"]?.lowercased() ?? ""
        return term != "dumb"
    }
}

@MainActor
final class TerminalLoadingSpinner {
    private let pendingTitles: [String]
    private let cachedLatestRefreshAt: Date?
    private let colorMode: ColorMode
    private let enabled: Bool

    private var frame: Int = 0
    private var progress: TerminalRefreshProgress?
    private var task: Task<Void, Never>?
    private var priorActions: [(signal: Int32, action: sigaction)] = []
    private var isStopped: Bool = false

    init(
        pendingTitles: [String],
        cachedLatestRefreshAt: Date?,
        colorMode: ColorMode,
        enabled: Bool = LoadingIndicator.isSupportedOnStderr
    ) {
        self.pendingTitles = pendingTitles
        self.cachedLatestRefreshAt = cachedLatestRefreshAt
        self.colorMode = colorMode
        self.enabled = enabled
        if pendingTitles.count > 1 {
            self.progress = TerminalRefreshProgress(completed: 0, total: pendingTitles.count)
        }
    }

    func start() {
        guard enabled, !isStopped, task == nil else { return }
        installSignalCleanup()
        render()
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, let self, !self.isStopped else { break }
                self.frame = (self.frame + 1) % LoadingIndicator.spinnerGlyphs.count
                self.render()
            }
        }
    }

    func update(progress: TerminalRefreshProgress) {
        self.progress = progress
        guard enabled, !isStopped else { return }
        render()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        task?.cancel()
        task = nil
        teardownSignalCleanup()
        if enabled {
            Self.writeStderr("\r\u{1B}[2K")
        }
    }

    private func render() {
        let width = max(20, TerminalScreen.currentSize().columns - 1)
        let line = LoadingIndicator.formatLine(
            frame: frame,
            pendingTitles: pendingTitles,
            progress: progress,
            cachedLatestRefreshAt: cachedLatestRefreshAt,
            width: width,
            colorMode: colorMode
        )
        Self.writeStderr("\r\u{1B}[2K" + line)
    }

    private func installSignalCleanup() {
        let ignoredHandler = unsafeBitCast(SIG_IGN, to: Int.self)
        for sig in [SIGINT, SIGTERM] {
            var current = sigaction()
            guard sigaction(sig, nil, &current) == 0,
                  unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self) != ignoredHandler
            else { continue }
            var newAction = sigaction()
            newAction.__sigaction_u.__sa_handler = clearSpinnerLineAndReraise
            sigemptyset(&newAction.sa_mask)
            newAction.sa_flags = SA_RESETHAND | SA_NODEFER
            var oldAction = sigaction()
            if sigaction(sig, &newAction, &oldAction) == 0 {
                priorActions.append((sig, oldAction))
            }
        }
    }

    private func teardownSignalCleanup() {
        for entry in priorActions {
            var oldAction = entry.action
            sigaction(entry.signal, &oldAction, nil)
        }
        priorActions.removeAll()
    }

    private nonisolated static func writeStderr(_ string: String) {
        let bytes = Array(string.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let n = Darwin.write(STDERR_FILENO, base.advanced(by: written), buffer.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}
