import Foundation

/// Parses `agy usage --json` (structured JSON) or legacy `agy -p "/usage"` (TSV / TTY table)
/// output into Runway's four Antigravity quota pool meters: Session, Weekly, Claude, and Claude Weekly.
///
/// Non-TTY stdout (what `ProcessRunner` receives via pipe) is tab-separated with ISO-8601 UTC resets:
/// ```
/// Gemini Models	Weekly Limit Remaining	31%	2026-12-08T06:52:23Z
/// Gemini Models	Five Hour Limit Remaining	92%	2026-12-04T11:37:18Z
/// Claude and GPT models	Weekly Limit Remaining	100%	1970-01-01T00:00:00Z
/// Claude and GPT models	Five Hour Limit Remaining	100%	1970-01-01T00:00:00Z
/// ```
/// TTY output uses a `Quota:` header, multi-space columns, and local timestamps (`2026-12-07 22:52 PST`).
/// Both formats are parsed; Unix epoch zero (`1970-01-01T00:00:00Z` / `1969-12-31 16:00 PST`) means the
/// window has not started and maps to `resetsAt = nil` and `periodDurationMs = nil`.
enum AntigravityUsageMapper {
    enum Bucket: CaseIterable, Hashable {
        case geminiSession
        case geminiWeekly
        case claudeSession
        case claudeWeekly

        var label: String {
            switch self {
            case .geminiSession: return AntigravityMetric.sessionLabel
            case .geminiWeekly: return AntigravityMetric.weeklyLabel
            case .claudeSession: return AntigravityMetric.claudeLabel
            case .claudeWeekly: return AntigravityMetric.claudeWeeklyLabel
            }
        }

        var periodMs: Int {
            switch self {
            case .geminiSession, .claudeSession: return MetricPeriod.sessionMs
            case .geminiWeekly, .claudeWeekly: return MetricPeriod.weekMs
            }
        }
    }

    private enum Pool {
        case gemini
        case claude
    }

    private enum Window {
        case session
        case weekly
    }

    /// Parse `agy usage --json` or legacy `agy -p "/usage"` output into ordered `MetricLine`s
    /// (`Session`, `Weekly`, `Claude`, `Claude Weekly`). Returns `nil` when no recognizable quota rows
    /// are present so the caller can fail loudly rather than rendering a blank snapshot.
    static func parseUsageOutput(_ output: String) -> [MetricLine]? {
        let clean = stripANSI(output)
        let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let jsonLines = parseJSONUsageOutput(trimmed) {
            return jsonLines
        }
        return parseTextUsageOutput(clean)
    }

    /// Parses structured `agy usage --json` output (`command.data.groups[].buckets[]`). Falls back to
    /// parsing the embedded `response` text field when structured groups are absent.
    private static func parseJSONUsageOutput(_ jsonText: String) -> [MetricLine]? {
        guard let root = ProviderParse.jsonObject(Data(jsonText.utf8)) else { return nil }
        var parsed: [Bucket: (used: Double, resetTime: Date?)] = [:]

        if let command = root["command"] as? [String: Any],
           let data = command["data"] as? [String: Any],
           let groups = data["groups"] as? [[String: Any]] {
            for group in groups {
                let groupName = group["name"] as? String
                for bucketDict in group["buckets"] as? [[String: Any]] ?? [] {
                    let bucketID = bucketDict["id"] as? String
                    let window = bucketDict["window"] as? String
                    guard let bucket = classifyJSONBucket(id: bucketID, window: window, groupName: groupName),
                          parsed[bucket] == nil,
                          let remainingFraction = ProviderParse.number(bucketDict["remaining_fraction"]),
                          remainingFraction.isFinite
                    else { continue }

                    let clamped = min(max(remainingFraction, 0), 1)
                    let used = ((1 - clamped) * 100).rounded()
                    let resetTime = (bucketDict["reset_time"] as? String).flatMap(parseResetTime)
                    parsed[bucket] = (used, resetTime)
                }
            }
        }

        if !parsed.isEmpty {
            return orderedMetricLines(from: parsed)
        }
        if let responseText = root["response"] as? String, !responseText.isEmpty {
            return parseTextUsageOutput(stripANSI(responseText))
        }
        return nil
    }

    private static func classifyJSONBucket(id: String?, window: String?, groupName: String?) -> Bucket? {
        if let rawID = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawID.isEmpty {
            switch rawID {
            case "gemini-5h": return .geminiSession
            case "gemini-weekly": return .geminiWeekly
            case "3p-5h", "claude-gpt-5h": return .claudeSession
            case "3p-weekly", "claude-gpt-weekly": return .claudeWeekly
            default: return nil
            }
        }
        guard let groupName, let pool = classifyPool(groupName), let rawWindow = window?.lowercased() else {
            return nil
        }
        if rawWindow == "5h" || rawWindow.contains("five") {
            return bucketFor(pool: pool, window: .session)
        }
        if rawWindow == "weekly" || rawWindow.contains("week") {
            return bucketFor(pool: pool, window: .weekly)
        }
        return nil
    }

    private static func parseTextUsageOutput(_ clean: String) -> [MetricLine]? {
        var parsed: [Bucket: (used: Double, resetTime: Date?)] = [:]

        for rawLine in clean.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.lowercased() == "quota:" { continue }

            let columns = splitColumns(trimmed)
            guard columns.count >= 3 else {
                AppLog.warn(LogTag.plugin("antigravity"), "agy /usage: skipping unparseable row with \(columns.count) column(s)")
                continue
            }

            guard let pool = classifyPool(columns[0]) else {
                AppLog.warn(LogTag.plugin("antigravity"), "agy /usage: skipping unrecognized pool '\(redactedField(columns[0]))'")
                continue
            }
            guard let (window, isRemaining) = classifyWindow(columns[1]) else {
                AppLog.warn(LogTag.plugin("antigravity"), "agy /usage: skipping unrecognized window '\(redactedField(columns[1]))'")
                continue
            }
            guard let percent = parsePercent(columns[2]) else {
                AppLog.warn(LogTag.plugin("antigravity"), "agy /usage: skipping invalid percentage '\(redactedField(columns[2]))'")
                continue
            }

            let bucket = bucketFor(pool: pool, window: window)
            guard parsed[bucket] == nil else { continue } // first row wins on duplicates

            let resetTime: Date?
            if columns.count >= 4 {
                resetTime = parseResetTime(columns[3])
            } else {
                resetTime = nil
            }

            let used = isRemaining ? (100 - percent).rounded() : percent.rounded()
            parsed[bucket] = (used, resetTime)
        }

        guard !parsed.isEmpty else { return nil }
        return orderedMetricLines(from: parsed)
    }

    private static func orderedMetricLines(from parsed: [Bucket: (used: Double, resetTime: Date?)]) -> [MetricLine] {
        Bucket.allCases.compactMap { bucket in
            guard let entry = parsed[bucket] else { return nil }
            // Omit `periodDurationMs` when there is no reset instant: `WidgetData.boundedSubtitle`
            // otherwise falls back to a static "Resets in 7d" label on untouched weekly meters,
            // and `paceContext` already requires a concrete `resetsAt`.
            return .progress(
                label: bucket.label,
                used: entry.used,
                limit: 100,
                format: .percent,
                resetsAt: entry.resetTime,
                periodDurationMs: entry.resetTime == nil ? nil : bucket.periodMs
            )
        }
    }

    // MARK: - Pure parsing helpers

    private static let ansiPattern = try! NSRegularExpression(pattern: #"\x1B\[[0-9:;<=>?]*[ -/]*[@-~]"#)
    private static let multiSpacePattern = try! NSRegularExpression(pattern: #"\s{2,}"#)

    static func stripANSI(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return ansiPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    private static func splitColumns(_ line: String) -> [String] {
        if line.contains("\t") {
            // Preserve column positions so an empty TSV cell does not shift later columns left.
            return line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let range = NSRange(line.startIndex..., in: line)
        let matches = multiSpacePattern.matches(in: line, range: range)
        guard !matches.isEmpty else { return [line] }

        var fields: [String] = []
        var cursor = line.startIndex
        for match in matches {
            guard let matchRange = Range(match.range, in: line) else { continue }
            let field = line[cursor..<matchRange.lowerBound].trimmingCharacters(in: .whitespaces)
            if !field.isEmpty { fields.append(field) }
            cursor = matchRange.upperBound
        }
        let tail = line[cursor...].trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { fields.append(tail) }
        return fields
    }

    private static func classifyPool(_ raw: String) -> Pool? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "gemini models" || lower == "gemini" {
            return .gemini
        }
        if lower.contains("claude") && !lower.contains("gemini") {
            return .claude
        }
        return nil
    }

    private static func classifyWindow(_ raw: String) -> (window: Window, isRemaining: Bool)? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let window: Window
        if lower.contains("five hour") || lower.contains("5-hour") || lower.contains("5 hour") || lower.contains("5h") {
            window = .session
        } else if lower.contains("weekly") || lower.contains("week") {
            window = .weekly
        } else {
            return nil
        }

        let hasRemaining = lower.contains("remaining")
        let hasUsed = lower.contains("used")
        guard hasRemaining != hasUsed else { return nil }
        return (window, hasRemaining)
    }

    private static func parsePercent(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("%") else { return nil }
        let numeric = trimmed.dropLast().trimmingCharacters(in: .whitespaces)
        guard let value = Double(numeric), value.isFinite else { return nil }
        return ProviderParse.clampPercent(value)
    }

    static func parseResetTime(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty || trimmed == "-" || lower == "n/a" || lower == "none" {
            return nil
        }

        let parsed: Date?
        if let iso = RunwayISO8601.date(from: trimmed) {
            parsed = iso
        } else {
            parsed = parseLocalTimestamp(trimmed)
        }

        guard let date = parsed else {
            AppLog.warn(LogTag.plugin("antigravity"), "agy /usage: unparseable reset timestamp '\(redactedField(trimmed))'")
            return nil
        }
        // `agy -p "/usage"` prints Unix epoch zero (`1970-01-01T00:00:00Z` / `1969-12-31 16:00 PST`)
        // when a quota window has not started yet.
        return date.timeIntervalSince1970 > 0 ? date : nil
    }

    /// Formats `agy` uses for local timestamps in its terminal table, such as `2026-12-07 22:52 PST`.
    private static let localTimestampFormatters: [DateFormatter] = [
        "yyyy-MM-dd HH:mm zzz",
        "yyyy-MM-dd HH:mm:ss zzz",
        "yyyy-MM-dd HH:mm X",
        "yyyy-MM-dd HH:mm XX",
        "yyyy-MM-dd HH:mm:ss X",
        "yyyy-MM-dd HH:mm:ss XX"
    ].map { format in
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    private static func parseLocalTimestamp(_ value: String) -> Date? {
        localTimestampFormatters.lazy.compactMap { $0.date(from: value) }.first
    }

    private static func redactedField(_ value: String) -> String {
        LogRedaction.bodyPreview(value, limit: 120)
    }

    private static func bucketFor(pool: Pool, window: Window) -> Bucket {
        switch (pool, window) {
        case (.gemini, .session): return .geminiSession
        case (.gemini, .weekly): return .geminiWeekly
        case (.claude, .session): return .claudeSession
        case (.claude, .weekly): return .claudeWeekly
        }
    }
}
