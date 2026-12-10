import Foundation

enum TextMetrics {
    /// Removes ANSI CSI sequences (`ESC [ ... letter`).
    static func stripANSI(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char == "\u{1B}" {
                let next = text.index(after: index)
                if next < text.endIndex && text[next] == "[" {
                    var cursor = text.index(after: next)
                    while cursor < text.endIndex {
                        if let ascii = text[cursor].asciiValue, ascii >= 0x40 && ascii <= 0x7E {
                            cursor = text.index(after: cursor)
                            break
                        }
                        cursor = text.index(after: cursor)
                    }
                    index = cursor
                    continue
                }
            }
            result.append(char)
            index = text.index(after: index)
        }
        return result
    }

    /// Terminal column width of a string (ignoring ANSI CSI sequences) without intermediate String allocation.
    static func visibleWidth(_ text: String) -> Int {
        let scalars = text.unicodeScalars
        var width = 0
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar.value == 0x1B {
                let next = scalars.index(after: index)
                if next < scalars.endIndex && scalars[next].value == 0x5B {
                    var cursor = scalars.index(after: next)
                    while cursor < scalars.endIndex {
                        let v = scalars[cursor].value
                        cursor = scalars.index(after: cursor)
                        if v >= 0x40 && v <= 0x7E { break }
                    }
                    index = cursor
                    continue
                }
            }
            width += scalarWidth(scalar)
            index = scalars.index(after: index)
        }
        return width
    }

    /// Truncates a plain (non-ANSI) string to fit `maxWidth` cells, adding `…` when clipped.
    static func truncatePlain(_ text: String, to maxWidth: Int) -> String {
        guard maxWidth > 0 else { return "" }
        guard visibleWidth(text) > maxWidth else { return text }
        if maxWidth == 1 { return "…" }
        var out = ""
        var used = 0
        let target = maxWidth - 1
        for char in text {
            let charWidth = char.unicodeScalars.reduce(0) { $0 + scalarWidth($1) }
            if used + charWidth > target { break }
            out.append(char)
            used += charWidth
        }
        return out + "…"
    }

    /// Truncates an ANSI-styled string to fit `maxWidth` visible columns cleanly, appending a reset if styled.
    static func truncateANSI(_ text: String, to maxWidth: Int, reset: String = "\u{1B}[0m") -> String {
        guard maxWidth > 0 else { return "" }
        guard visibleWidth(text) > maxWidth else { return text }
        if maxWidth == 1 { return "…" }
        var out = ""
        var used = 0
        var sawEscape = false
        let target = maxWidth - 1
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char == "\u{1B}" {
                let next = text.index(after: index)
                if next < text.endIndex && text[next] == "[" {
                    sawEscape = true
                    var cursor = text.index(after: next)
                    while cursor < text.endIndex {
                        if let ascii = text[cursor].asciiValue, ascii >= 0x40 && ascii <= 0x7E {
                            cursor = text.index(after: cursor)
                            break
                        }
                        cursor = text.index(after: cursor)
                    }
                    out.append(contentsOf: text[index..<cursor])
                    index = cursor
                    continue
                }
            }
            let charWidth = char.unicodeScalars.reduce(0) { $0 + scalarWidth($1) }
            if used + charWidth > target { break }
            out.append(char)
            used += charWidth
            index = text.index(after: index)
        }
        out.append("…")
        if sawEscape && !reset.isEmpty { out.append(reset) }
        return out
    }

    static func padRight(_ text: String, to targetWidth: Int, reset: String = "\u{1B}[0m") -> String {
        let width = visibleWidth(text)
        if width == targetWidth { return text }
        if width > targetWidth {
            let truncated = truncateANSI(text, to: targetWidth, reset: reset)
            let gap = max(0, targetWidth - visibleWidth(truncated))
            return gap > 0 ? truncated + String(repeating: " ", count: gap) : truncated
        }
        return text + String(repeating: " ", count: targetWidth - width)
    }

    static func padLeft(_ text: String, to targetWidth: Int, reset: String = "\u{1B}[0m") -> String {
        let width = visibleWidth(text)
        if width == targetWidth { return text }
        if width > targetWidth {
            let truncated = truncateANSI(text, to: targetWidth, reset: reset)
            let gap = max(0, targetWidth - visibleWidth(truncated))
            return gap > 0 ? String(repeating: " ", count: gap) + truncated : truncated
        }
        return String(repeating: " ", count: targetWidth - width) + text
    }

    static func joinLeftRight(
        left: String,
        right: String,
        width: Int,
        minGap: Int = 1,
        reset: String = "\u{1B}[0m"
    ) -> String {
        guard width > 0 else { return "" }
        let rightWidth = visibleWidth(right)
        if rightWidth == 0 {
            return padRight(left, to: width, reset: reset)
        }
        if rightWidth >= width {
            return padRight(truncateANSI(right, to: width, reset: reset), to: width, reset: reset)
        }
        let maxLeft = max(0, width - rightWidth - minGap)
        let clippedLeft = visibleWidth(left) > maxLeft
            ? truncateANSI(left, to: maxLeft, reset: reset)
            : left
        let gap = max(0, width - visibleWidth(clippedLeft) - rightWidth)
        return clippedLeft + String(repeating: " ", count: gap) + right
    }

    private static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v == 0 || v < 0x20 || (v >= 0x7F && v < 0xA0) { return 0 }
        if (0x0300...0x036F).contains(v)
            || (0x1AB0...0x1AFF).contains(v)
            || (0x1DC0...0x1DFF).contains(v)
            || (0x20D0...0x20FF).contains(v)
            || (0xFE00...0xFE0F).contains(v)
            || (0xFE20...0xFE2F).contains(v) {
            return 0
        }
        if (0x1100...0x115F).contains(v)
            || (0x2E80...0x303E).contains(v)
            || (0x3041...0x33FF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE19).contains(v)
            || (0xFE30...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x1F300...0x1FAFF).contains(v)
            || (0x20000...0x2FFFD).contains(v) {
            return 2
        }
        return 1
    }
}
