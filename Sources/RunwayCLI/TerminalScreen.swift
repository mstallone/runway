import Darwin
import Foundation

struct TerminalSize: Equatable, Sendable {
    let columns: Int
    let rows: Int
}

enum TerminalKey: Equatable, Sendable {
    case up
    case down
    case pageUp
    case pageDown
    case home
    case end
    case enter
    case space
    case escape
    case ctrlC
    case ctrlD
    case ctrlU
    case char(Character)
}

/// Stateful parser for raw terminal input bytes that safely buffers incomplete ANSI escape
/// sequences across read boundaries instead of misinterpreting a split `ESC [` as a quit key.
struct KeySequenceParser: Sendable {
    private var pending: [UInt8] = []

    /// True when a bare trailing `ESC` (0x1B) is buffered waiting for a short sequence timeout.
    var hasPendingEscape: Bool {
        pending == [0x1B]
    }

    /// Emits `.escape` if a lone `ESC` is still buffered after the disambiguation timeout.
    mutating func flushPendingEscape() -> TerminalKey? {
        guard pending == [0x1B] else { return nil }
        pending.removeAll(keepingCapacity: true)
        return .escape
    }

    mutating func feed(_ bytes: [UInt8]) -> [TerminalKey] {
        guard !bytes.isEmpty else { return [] }
        let input = pending + bytes
        pending.removeAll(keepingCapacity: true)

        var keys: [TerminalKey] = []
        var idx = 0
        while idx < input.count {
            let b = input[idx]
            switch b {
            case 0x03: // Ctrl-C
                keys.append(.ctrlC)
                idx += 1
            case 0x04: // Ctrl-D
                keys.append(.ctrlD)
                idx += 1
            case 0x15: // Ctrl-U
                keys.append(.ctrlU)
                idx += 1
            case 0x0D, 0x0A: // CR / LF
                keys.append(.enter)
                idx += 1
            case 0x20:
                keys.append(.space)
                idx += 1
            case 0x1B: // ESC or escape sequence
                // Always buffer a lone trailing ESC so a sequence split immediately after `0x1B`
                // (e.g. over SSH) never triggers a premature quit; the caller flushes after ~35ms.
                if idx + 1 >= input.count {
                    pending = [0x1B]
                    return keys
                }
                let next = input[idx + 1]
                if next == 0x5B { // CSI: ESC [ ...
                    var end = idx + 2
                    while end < input.count && !(input[end] >= 0x40 && input[end] <= 0x7E) {
                        end += 1
                    }
                    if end >= input.count {
                        // Incomplete CSI sequence — buffer until next read.
                        pending = Array(input[idx...])
                        return keys
                    }
                    let params = Array(input[(idx + 2)..<end])
                    let finalByte = input[end]
                    if let key = Self.decodeCSI(params: params, finalByte: finalByte) {
                        keys.append(key)
                    }
                    idx = end + 1
                } else if next == 0x4F { // SS3: ESC O x (application cursor arrows / Home / End)
                    if idx + 2 >= input.count {
                        pending = Array(input[idx...])
                        return keys
                    }
                    if let key = Self.decodeSS3(input[idx + 2]) {
                        keys.append(key)
                    }
                    idx += 3
                } else {
                    // Alt+key or 2-byte sequence — consume without quitting.
                    idx += 2
                }
            default:
                if b >= 0x21 && b < 0x7F {
                    keys.append(.char(Character(UnicodeScalar(b))))
                }
                idx += 1
            }
        }
        return keys
    }

    private static func decodeCSI(params: [UInt8], finalByte: UInt8) -> TerminalKey? {
        switch (params, finalByte) {
        case ([], 0x41): return .up
        case ([], 0x42): return .down
        case ([], 0x48): return .home
        case ([], 0x46): return .end
        case ([0x35], 0x7E): return .pageUp
        case ([0x36], 0x7E): return .pageDown
        case ([0x31], 0x7E), ([0x37], 0x7E): return .home
        case ([0x34], 0x7E), ([0x38], 0x7E): return .end
        default: return nil
        }
    }

    private static func decodeSS3(_ byte: UInt8) -> TerminalKey? {
        switch byte {
        case 0x41: return .up
        case 0x42: return .down
        case 0x48: return .home
        case 0x46: return .end
        default: return nil
        }
    }
}

enum TerminalScreen {
    static var isStdoutTTY: Bool {
        isatty(STDOUT_FILENO) == 1
    }

    static var isInteractiveTTY: Bool {
        isatty(STDIN_FILENO) == 1 && isStdoutTTY
    }

    static func currentSize() -> TerminalSize {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 {
            return TerminalSize(columns: Int(ws.ws_col), rows: Int(ws.ws_row))
        }
        return TerminalSize(columns: 88, rows: 28)
    }

    static func writeAll(_ string: String) {
        guard !string.isEmpty else { return }
        let bytes = Array(string.utf8)
        bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    /// Writes a complete frame in one call, clearing each row *before* writing its content so
    /// xterm-style pending-wrap at the rightmost column never erases the right box border.
    static func writeFrame(_ lines: [String]) {
        var output = "\u{1B}[H"
        output.reserveCapacity(lines.reduce(0) { $0 + $1.utf8.count + 10 })
        for (index, line) in lines.enumerated() {
            if index > 0 { output += "\n" }
            output += "\u{1B}[2K"
            output += line
        }
        output += "\u{1B}[J"
        writeAll(output)
    }

    /// Convenience stateless wrapper for tests and one-shot decoding (flushes any trailing bare ESC).
    static func parseKeys(from bytes: [UInt8]) -> [TerminalKey] {
        var parser = KeySequenceParser()
        var keys = parser.feed(bytes)
        if let esc = parser.flushPendingEscape() {
            keys.append(esc)
        }
        return keys
    }
}

/// Enters alternate screen buffer, hides cursor, and configures raw stdin; always restores on exit.
final class RawTerminalGuard {
    private var originalTermios = termios()
    private var hasOriginal = false
    private var active = false

    func enter() {
        guard !active else { return }
        if tcgetattr(STDIN_FILENO, &originalTermios) == 0 {
            hasOriginal = true
            var raw = originalTermios
            raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG | IEXTEN)
            raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
            // VMIN=1 ensures read() only returns 0 on genuine EOF, never on spurious wakeups.
            raw.c_cc.16 = 1 // VMIN
            raw.c_cc.17 = 0 // VTIME
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        }
        TerminalScreen.writeAll("\u{1B}[?1049h\u{1B}[?25l\u{1B}[H")
        active = true
    }

    func restore() {
        guard active else { return }
        active = false
        TerminalScreen.writeAll("\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l")
        if hasOriginal {
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &originalTermios)
        }
    }

    deinit {
        restore()
    }
}
