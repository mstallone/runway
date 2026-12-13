import Foundation
import Runway

enum ColorMode: Equatable, Sendable {
    case none
    case ansi256
    case trueColor

    static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        noColorFlag: Bool,
        isTTY: Bool
    ) -> ColorMode {
        if noColorFlag || !isTTY { return .none }
        if let noColor = environment["NO_COLOR"], !noColor.isEmpty { return .none }
        if environment["TERM"]?.lowercased() == "dumb" { return .none }
        if let colorTerm = environment["COLORTERM"]?.lowercased(),
           colorTerm.contains("truecolor") || colorTerm.contains("24bit") {
            return .trueColor
        }
        return .ansi256
    }
}

struct RGB: Equatable, Sendable {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let fallback256: UInt8
}

struct TerminalPalette: Sendable {
    let mode: ColorMode

    static let blue = RGB(r: 59, g: 130, b: 246, fallback256: 39)
    static let sky = RGB(r: 56, g: 189, b: 248, fallback256: 45)
    static let green = RGB(r: 34, g: 197, b: 94, fallback256: 77)
    static let amber = RGB(r: 245, g: 158, b: 11, fallback256: 214)
    static let red = RGB(r: 239, g: 68, b: 68, fallback256: 203)
    static let indigo = RGB(r: 129, g: 140, b: 248, fallback256: 105)

    static let white = RGB(r: 248, g: 250, b: 252, fallback256: 255)
    static let lightText = RGB(r: 226, g: 232, b: 240, fallback256: 253)
    static let mutedText = RGB(r: 148, g: 163, b: 184, fallback256: 246)
    static let dimText = RGB(r: 100, g: 116, b: 139, fallback256: 242)
    static let border = RGB(r: 71, g: 85, b: 105, fallback256: 240)
    static let subtleRule = RGB(r: 51, g: 65, b: 85, fallback256: 238)
    static let track = RGB(r: 51, g: 61, b: 77, fallback256: 238)
    static let selectedBorder = RGB(r: 96, g: 165, b: 250, fallback256: 75)

    func fg(_ color: RGB) -> String {
        switch mode {
        case .none: ""
        case .ansi256: "\u{1B}[38;5;\(color.fallback256)m"
        case .trueColor: "\u{1B}[38;2;\(color.r);\(color.g);\(color.b)m"
        }
    }

    func bg(_ color: RGB) -> String {
        switch mode {
        case .none: ""
        case .ansi256: "\u{1B}[48;5;\(color.fallback256)m"
        case .trueColor: "\u{1B}[48;2;\(color.r);\(color.g);\(color.b)m"
        }
    }

    var reset: String { mode == .none ? "" : "\u{1B}[0m" }
    var bold: String { mode == .none ? "" : "\u{1B}[1m" }

    func styled(_ text: String, fg color: RGB? = nil, bold isBold: Bool = false) -> String {
        guard mode != .none, !text.isEmpty else { return text }
        var prefix = ""
        if isBold { prefix += bold }
        if let color { prefix += fg(color) }
        return prefix.isEmpty ? text : "\(prefix)\(text)\(reset)"
    }

    func severityColor(_ severity: TerminalSeverity) -> RGB {
        switch severity {
        case .normal: Self.blue
        case .warning: Self.amber
        case .critical: Self.red
        case .noData: Self.dimText
        }
    }

    /// High-resolution horizontal bar using 8th-block fractional glyphs (`▏▎▍▌▋▊▉█`) over a tinted
    /// track, with an optional crisp vertical pace tick (`┃`) matching Runway's macOS meter.
    func renderBar(
        fraction rawFraction: Double,
        width: Int,
        severity: TerminalSeverity,
        paceTick: Double? = nil
    ) -> String {
        let clampedWidth = max(4, width)
        let fraction = min(max(rawFraction.isFinite ? rawFraction : 0, 0), 1)
        let totalEighths = Int((fraction * Double(clampedWidth * 8)).rounded())
        let fullCells = totalEighths / 8
        let remainder = totalEighths % 8

        let tickIndex: Int? = paceTick.map { tick in
            let clamped = min(max(tick.isFinite ? tick : 0, 0), 1)
            return min(clampedWidth - 1, max(0, Int((clamped * Double(clampedWidth)).rounded(.down))))
        }

        if mode == .none {
            var chars: [Character] = []
            chars.reserveCapacity(clampedWidth)
            for idx in 0..<clampedWidth {
                if idx == tickIndex {
                    chars.append("|")
                } else if idx < fullCells {
                    chars.append("█")
                } else if idx == fullCells && remainder >= 4 {
                    chars.append("▌")
                } else {
                    chars.append("░")
                }
            }
            return String(chars)
        }

        let partialGlyphs: [Character] = [" ", "▏", "▎", "▍", "▌", "▋", "▊", "▉"]
        let fillRGB = severityColor(severity)
        let trackRGB = Self.track

        // Build contiguous ANSI style runs instead of emitting fg+bg+reset per cell (~8x smaller output).
        enum RunStyle: Equatable {
            case filled
            case partial
            case track
            case tickOnFill
            case tickOnTrack
        }

        var out = ""
        out.reserveCapacity(clampedWidth * 4 + 64)
        var activeStyle: RunStyle?

        func applyStyle(_ style: RunStyle) {
            guard activeStyle != style else { return }
            activeStyle = style
            switch style {
            case .filled:
                out += "\(fg(fillRGB))\(bg(fillRGB))"
            case .partial:
                out += "\(fg(fillRGB))\(bg(trackRGB))"
            case .track:
                out += "\(fg(trackRGB))\(bg(trackRGB))"
            case .tickOnFill:
                out += "\(fg(Self.white))\(bg(fillRGB))"
            case .tickOnTrack:
                out += "\(fg(Self.white))\(bg(trackRGB))"
            }
        }

        for idx in 0..<clampedWidth {
            if idx == tickIndex {
                let onFill = idx < fullCells || (idx == fullCells && remainder >= 4)
                applyStyle(onFill ? .tickOnFill : .tickOnTrack)
                out.append("┃")
            } else if idx < fullCells {
                applyStyle(.filled)
                out.append("█")
            } else if idx == fullCells && remainder > 0 {
                applyStyle(.partial)
                out.append(partialGlyphs[remainder])
            } else {
                applyStyle(.track)
                out.append(" ")
            }
        }
        if activeStyle != nil {
            out += reset
        }
        return out
    }

    /// Compact inline sparkline (`▁▂▃▄▅▆▇█`) for a daily usage trend row.
    func renderSparkline(values: [Double], maxWidth: Int) -> String {
        guard !values.isEmpty, maxWidth > 0 else { return "" }
        let levels: [Character] = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
        let sampled = resample(values: values, targetCount: min(values.count, maxWidth))
        let maxVal = sampled.max() ?? 0

        if maxVal <= 0 {
            return styled(String(repeating: "▁", count: sampled.count), fg: Self.dimText)
        }

        var out = ""
        for val in sampled {
            let ratio = min(max(val / maxVal, 0), 1)
            let levelIdx = val <= 0 ? 0 : min(levels.count - 1, max(1, Int((ratio * Double(levels.count - 1)).rounded())))
            let glyph = String(levels[levelIdx])
            let color: RGB
            if val <= 0 {
                color = Self.dimText
            } else if ratio >= 0.75 {
                color = Self.sky
            } else if ratio >= 0.35 {
                color = Self.blue
            } else {
                color = Self.indigo
            }
            out += styled(glyph, fg: color)
        }
        return out
    }

    /// Multi-row Unicode bar chart for expanded / inspect Usage Trend views.
    func renderBarChart(points: [TerminalChartPoint], width: Int, height: Int = 4) -> [String] {
        guard !points.isEmpty, width >= 14, height >= 2 else { return [] }
        let values = points.map(\.value)
        let peakPoint = points.max(by: { $0.value < $1.value })
        let compactPeak = compactAxisLabel(peakPoint?.valueLabel ?? "")
        let yAxisWidth = min(9, max(4, TextMetrics.visibleWidth(compactPeak))) + 1
        let plotWidth = max(6, width - yAxisWidth - 1)

        // Expand bar width smoothly when there are few points so short histories stay legible.
        let barStride = max(1, min(4, plotWidth / max(1, values.count)))
        let barFillCols = barStride >= 3 ? barStride - 1 : barStride
        let targetBuckets = max(1, min(values.count, plotWidth / barStride))
        let sampled = resample(values: values, targetCount: targetBuckets)
        let renderedPlotWidth = sampled.count * barStride
        let maxVal = sampled.max() ?? 0
        let blocks: [Character] = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]

        var lines: [String] = []
        for row in stride(from: height - 1, through: 0, by: -1) {
            let axisText: String
            if row == height - 1 {
                axisText = TextMetrics.padLeft(TextMetrics.truncatePlain(compactPeak, to: yAxisWidth - 1), to: yAxisWidth - 1) + " "
            } else if row == 0 {
                axisText = TextMetrics.padLeft("0", to: yAxisWidth - 1) + " "
            } else {
                axisText = String(repeating: " ", count: yAxisWidth)
            }
            var barLine = ""
            for val in sampled {
                let normalized = maxVal > 0 ? min(max(val / maxVal, 0), 1) : 0
                let scaled = normalized * Double(height)
                let rowFill = min(max(scaled - Double(row), 0), 1)
                let eighths = Int((rowFill * 8).rounded())
                if eighths == 0 {
                    barLine += String(repeating: " ", count: barStride)
                } else {
                    let color: RGB = normalized >= 0.75 ? Self.sky : (normalized >= 0.35 ? Self.blue : Self.indigo)
                    let barGlyph = String(repeating: String(blocks[eighths]), count: barFillCols)
                    let gap = String(repeating: " ", count: barStride - barFillCols)
                    barLine += styled(barGlyph, fg: color) + gap
                }
            }
            let axisStyled = styled(axisText, fg: Self.dimText)
            let ruleGlyph = styled("│", fg: Self.subtleRule)
            lines.append(axisStyled + ruleGlyph + barLine)
        }

        let firstDate = points.first?.label ?? ""
        let lastDate = points.last?.label ?? ""
        let axisLabelWidth = max(renderedPlotWidth, min(plotWidth, firstDate.count + lastDate.count + 2))
        let dateAxis = TextMetrics.joinLeftRight(
            left: firstDate,
            right: lastDate,
            width: axisLabelWidth,
            minGap: 1
        )
        let baseline = String(repeating: " ", count: yAxisWidth) + styled("└" + String(repeating: "─", count: axisLabelWidth), fg: Self.subtleRule)
        let labels = String(repeating: " ", count: yAxisWidth + 1) + styled(dateAxis, fg: Self.dimText)
        lines.append(baseline)
        lines.append(labels)
        return lines
    }

    private func compactAxisLabel(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" token", " tokens", " credits", " requests"] {
            if trimmed.lowercased().hasSuffix(suffix) {
                return String(trimmed.dropLast(suffix.count))
            }
        }
        return trimmed
    }

    private func resample(values: [Double], targetCount: Int) -> [Double] {
        guard targetCount > 0, !values.isEmpty else { return [] }
        guard values.count > targetCount else { return values }
        var buckets: [Double] = []
        buckets.reserveCapacity(targetCount)
        for index in 0..<targetCount {
            let start = index * values.count / targetCount
            let end = max(start + 1, (index + 1) * values.count / targetCount)
            let slice = values[start..<min(end, values.count)]
            buckets.append(slice.max() ?? 0)
        }
        return buckets
    }
}
