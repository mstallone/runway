import Foundation

struct ClaudeMappedUsage: Equatable, Sendable {
    var plan: String?
    var lines: [MetricLine]
    /// Provider header notice (amber triangle + tooltip) riding along with this usage, e.g. the
    /// rate-limited warning. `nil` for a clean fetch.
    var warning: String?
    /// What the user can do about `warning` — see `ProviderSnapshot.WarningAction`. The rate-limited
    /// notice is the one that must stay `.wait`: it tells the user manual refreshes make things worse,
    /// so the header triangle it drives must not offer one.
    var warningAction: ProviderSnapshot.WarningAction = .refresh
    /// When the live-limit lines were fetched, and which account Claude Code's state file named for
    /// the login that fetched them. Set by the provider on a live result and carried with it when
    /// that result is served again through a rate limit, so the snapshot keeps the limits' real age
    /// and account. `nil` on a result with no carried limits.
    var limitsFetchedAt: Date? = nil
    var limitsIdentityKey: String? = nil
    /// True when the live usage payload explicitly reported `extra_usage.is_enabled == false`,
    /// so `ClaudeProvider` can mark `<providerID>.extra` inapplicable instead of rendering "No data".
    var extraUsageDisabled: Bool = false
}

enum ClaudeUsageMapper {
    static let sessionPeriodMs = MetricPeriod.sessionMs
    static let weeklyPeriodMs = MetricPeriod.weekMs

    static func mapUsageResponse(_ response: HTTPResponse, credentials: ClaudeOAuth, now: Date = Date()) throws -> ClaudeMappedUsage {
        try ProviderAuthRetry.requireSuccess(
            response,
            authExpired: ClaudeAuthError.loginRenewalRequired,
            requestFailed: { ClaudeUsageError.requestFailed($0) }
        )

        guard let body = ProviderParse.jsonObject(response.body) else {
            throw ClaudeUsageError.invalidResponse
        }

        var lines: [MetricLine] = []
        appendUsageWindow(body["five_hour"], label: "Session", periodDurationMs: sessionPeriodMs, to: &lines)
        appendUsageWindow(body["seven_day"], label: "Weekly", periodDurationMs: weeklyPeriodMs, to: &lines)
        appendUsageWindow(body["seven_day_sonnet"], label: "Sonnet", periodDurationMs: weeklyPeriodMs, to: &lines)
        appendScopedWeeklyLimit(body["limits"], modelName: "Fable", label: "Fable", to: &lines)
        appendExtraUsage(body["extra_usage"], to: &lines)
        appendResetGrants(body["cedar_ember"], now: now, to: &lines)
        let extraUsageDisabled = (body["extra_usage"] as? [String: Any])?["is_enabled"] as? Bool == false

        return ClaudeMappedUsage(
            plan: formatPlan(subscriptionType: credentials.subscriptionType, rateLimitTier: credentials.rateLimitTier),
            lines: lines,
            extraUsageDisabled: extraUsageDisabled
        )
    }

    /// Snapshot shown when the usage endpoint rate-limits us and there is no last-good usage to fall back
    /// on (e.g. the first fetch after launch): a status badge plus the staleness note, no live bars.
    static func rateLimitedUsage(credentials: ClaudeOAuth, retryAfterSeconds: Int?) -> ClaudeMappedUsage {
        let retryText = retryAfterSeconds.map(formatRateLimitMinutes)
        let waitText = retryText.map { "Rate limited, retry in ~\($0)" } ?? "Rate limited, try again later"
        return ClaudeMappedUsage(
            plan: formatPlan(subscriptionType: credentials.subscriptionType, rateLimitTier: credentials.rateLimitTier),
            lines: [
                .badge(label: "Status", text: waitText, colorHex: "#F59E0B"),
                rateLimitedNote(retryAfterSeconds: retryAfterSeconds)
            ],
            warning: rateLimitedWarning(retryAfterSeconds: retryAfterSeconds),
            warningAction: .wait
        )
    }

    /// Provider header warning (the amber triangle + tooltip) for the rate-limited state. The badge/note
    /// lines above only render when their metrics are enabled in the layout, so without this the default
    /// dashboard showed bare "No data" rows with no hint of why. Also warns the
    /// user off manual refreshes, which extend Anthropic's rate limiting — which is why every snapshot
    /// carrying it marks itself `.wait`, leaving the header triangle inert instead of offering the
    /// refresh this very sentence warns against.
    static func rateLimitedWarning(retryAfterSeconds: Int?) -> String {
        let base = "Updates blocked by Anthropic. Be patient — manual refreshes will make it worse."
        guard let retryText = retryAfterSeconds.map(formatRateLimitMinutes) else { return base }
        return "\(base) Retrying in ~\(retryText)."
    }

    /// Provider warning shown on the Claude header (the amber triangle + tooltip, like Z.ai's "no coding
    /// plan" notice) when the stored login can't read live usage because it lacks the `user:profile` scope
    /// (an inference-only token, e.g. from `claude setup-token`). Without it the Session / Weekly bars just
    /// read "No data" with no hint that a re-login restores them. The scanned spend tiles are unaffected
    /// and still load.
    static let missingProfileScopeWarning = "Re-login for live usage. Run `claude` and sign in again to restore session and weekly limits."

    /// The "live usage is rate limited" note appended to a last-good snapshot so the still-shown bars are
    /// flagged as possibly stale. Shared with `rateLimitedUsage` so the wording stays in one place.
    static func rateLimitedNote(retryAfterSeconds: Int?) -> MetricLine {
        let retryText = retryAfterSeconds.map(formatRateLimitMinutes)
        let noteText = retryText.map { "Live usage rate limited - retry in ~\($0)" } ?? "Live usage rate limited - data may be stale"
        return .text(label: "Note", value: noteText)
    }

    static let maxRetryAfterSeconds = 60 * 60

    static func parseRetryAfterSeconds(_ response: HTTPResponse, now: Date = Date()) -> Int? {
        guard let raw = response.header("retry-after")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            return Int(min(seconds, Double(Self.maxRetryAfterSeconds)).rounded(.up))
        }
        if let date = HTTPDateFormatter.date(from: raw) {
            let seconds = date.timeIntervalSince(now)
            guard seconds.isFinite else { return nil }
            return max(0, Int(min(seconds, Double(Self.maxRetryAfterSeconds)).rounded(.up)))
        }
        return nil
    }

    static func formatPlan(subscriptionType: String?, rateLimitTier: String?) -> String? {
        guard let raw = subscriptionType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        // The base is NEVER inferred from the tier string: rate-limit buckets don't have to track the
        // subscription family (a Team seat can ride a `claude_max_*` bucket). Family freshness comes
        // from the state file's explicit `organizationType` instead, via `displayOAuth`.
        let base = raw.titleCased(separator: { $0 == " " }, lowercasingTail: true)
        let tier = (rateLimitTier ?? "").lowercased()
        if base == "Ultra" || (base == "Max" && (tier.contains("ultra") || tier.contains("20x"))) {
            return "Ultra"
        }
        if base == "Max" { return "Max" }

        guard let match = tier.range(of: #"\d+x"#, options: .regularExpression) else {
            return base
        }
        return "\(base) \(tier[match])"
    }

    /// An Enterprise organization is billed by what it spends, so its Extra Usage row is the whole
    /// monthly bill rather than overage beyond a plan.
    static func lineTitles(plan: String?) -> [String: String] {
        plan?.hasPrefix("Enterprise") == true ? ["Extra usage spent": "Spend"] : [:]
    }

    private static func appendUsageWindow(_ value: Any?, label: String, periodDurationMs: Int, to lines: inout [MetricLine]) {
        guard let object = value as? [String: Any],
              let used = ProviderParse.number(object["utilization"])
        else {
            return
        }
        lines.append(.progress(
            label: label,
            used: used,
            limit: 100,
            format: .percent,
            resetsAt: resetDate(object["resets_at"]),
            periodDurationMs: periodDurationMs
        ))
    }

    /// A model-scoped weekly limit from the `limits` array — `kind: "weekly_scoped"` with
    /// `scope.model.display_name` naming the model (e.g. "Fable"). Anthropic moved the per-model
    /// weekly windows off the legacy top-level `seven_day_<model>` keys (which now come back null)
    /// and into this array, so each scoped row is read by display name. `percent` is 0–100.
    private static func appendScopedWeeklyLimit(_ limits: Any?, modelName: String, label: String, to lines: inout [MetricLine]) {
        guard let array = limits as? [Any] else { return }
        for entry in array {
            guard let object = entry as? [String: Any],
                  object["kind"] as? String == "weekly_scoped",
                  let scope = object["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  model["display_name"] as? String == modelName,
                  let used = ProviderParse.number(object["percent"])
            else { continue }
            lines.append(.progress(
                label: label,
                used: used,
                limit: 100,
                format: .percent,
                resetsAt: resetDate(object["resets_at"]),
                periodDurationMs: weeklyPeriodMs
            ))
            return
        }
    }

    private static func appendExtraUsage(_ value: Any?, to lines: inout [MetricLine]) {
        guard let object = value as? [String: Any], object["is_enabled"] as? Bool == true else {
            return
        }

        let rawCurrency = (object["currency"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .nilIfEmpty
        let nonUSDCurrency = rawCurrency == "USD" ? nil : rawCurrency
        let decimalPlaces = min(max(ProviderParse.number(object["decimal_places"]) ?? 2, 0), 6)
        let minorUnits = pow(10, decimalPlaces)
        let usedMinor = ProviderParse.number(object["used_credits"]) ?? 0
        let used = usedMinor.rounded() / minorUnits
        if let limitMinor = ProviderParse.number(object["monthly_limit"]), limitMinor > 0 {
            lines.append(.progress(
                label: "Extra usage spent",
                used: used,
                limit: limitMinor.rounded() / minorUnits,
                format: nonUSDCurrency.map { .currency(code: $0) } ?? .dollars
            ))
        } else {
            // No monthly cap: an unbounded spend, carried raw so it formats through `MetricFormatter`
            // (compact like the spend tiles, e.g. "$1.2K spent") instead of a baked full-currency string.
            lines.append(.values(
                label: "Extra usage spent",
                values: [MetricValue(number: used, kind: .dollars, currencyCode: nonUSDCurrency)]
            ))
        }
    }

    static let resetGrantsLabel = "Rate Limit Resets"

    /// Maps a `GET /api/oauth/usage?cedar_ember=1&skip_spend=1` response into the optional Rate
    /// Limit Resets row. Throws on non-2xx or invalid JSON so callers can distinguish a failed read
    /// from an eligible-false or null-block answer.
    static func mapResetGrantsResponse(_ response: HTTPResponse, now: Date = Date()) throws -> MetricLine? {
        guard (200..<300).contains(response.statusCode) else {
            throw ClaudeUsageError.requestFailed(response.statusCode)
        }
        guard let body = ProviderParse.jsonObject(response.body) else {
            throw ClaudeUsageError.invalidResponse
        }
        var lines: [MetricLine] = []
        appendResetGrants(body["cedar_ember"], now: now, to: &lines)
        return lines.first
    }

    /// Usage-limit reset grants from the `cedar_ember` block (e.g. a model launch's "one usage-limit
    /// reset for Pro and Max"), shown read-only like Codex's and Grok's reset rows: the row reads
    /// "N available" and each remaining reset's grant deadline (`ends_at`) rides along in `expiriesAt`
    /// for the resets popover and the expiry reminders. A grant with several resets left contributes
    /// one expiry per reset, up to `maxResetGrants` in total. Grants already past their deadline or with
    /// none left are skipped. An
    /// ineligible account (`eligible: false`) reads "0 available"; a missing or `null` block (plans
    /// outside the program) emits no row. Paused grants still count: they are owned, just not usable
    /// this instant.
    private static func appendResetGrants(_ value: Any?, now: Date, to lines: inout [MetricLine]) {
        guard let object = value as? [String: Any] else { return }
        var count = 0
        var expiries: [Date] = []
        var overCap = false
        if object["eligible"] as? Bool == true {
            for case let grant as [String: Any] in object["grants"] as? [Any] ?? [] {
                guard let left = ProviderParse.number(grant["resets_left"]), left >= 1 else { continue }
                let endsAt = grantDeadline(grant["ends_at"])
                if let endsAt, endsAt <= now { continue }
                // Compared as a Double BEFORE converting: the field is external and unbounded, and
                // `Int(1e19)` traps while a merely huge value would build a huge expiry list.
                let room = maxResetGrants - count
                let resets = left > Double(room) ? room : Int(left.rounded(.down))
                overCap = overCap || left > Double(room)
                count += resets
                if let endsAt { expiries += Array(repeating: endsAt, count: resets) }
            }
        }
        if overCap {
            AppLog.warn(LogTag.plugin("claude"), "reset grants exceed the \(maxResetGrants)-reset cap; showing \(maxResetGrants)")
        }
        lines.append(resetGrantsLine(count: count, expiries: expiries.sorted()))
    }

    /// Upper bound on the resets one account can show, across all grants. Grants are one-off promos
    /// (one or two resets each), so a real account sits far below this; the bound exists because
    /// `resets_left` comes straight off the wire and each reset becomes a popover node (the timeline
    /// does not scroll) and a reminder candidate. An over-cap response is clamped and logged rather
    /// than trusted or dropped: the account does have resets, just not a count worth believing.
    static let maxResetGrants = 10

    /// A grant's `ends_at`. Absent or `null` is a grant without a deadline. A value that is present but
    /// unreadable also yields no date (the reset still counts), but is logged: the row then shows no
    /// deadline and sends no reminder for a reset that does have one.
    private static func grantDeadline(_ value: Any?) -> Date? {
        guard let value, !(value is NSNull) else { return nil }
        guard let date = resetDate(value) else {
            AppLog.warn(LogTag.plugin("claude"), "reset grant ends_at could not be parsed; counting the reset without a deadline")
            return nil
        }
        return date
    }

    private static func resetGrantsLine(count: Int, expiries: [Date]) -> MetricLine {
        .values(
            label: resetGrantsLabel,
            values: [MetricValue(number: Double(count), kind: .count, label: "available")],
            expiriesAt: expiries
        )
    }

    /// Last-good usage can be served for a whole rate-limit cooldown, long enough for a grant to pass
    /// its deadline. Drop the resets that lapsed since the fetch (count and expiry together) so a
    /// stale row never offers a reset Anthropic no longer honors. Resets without a deadline carry no
    /// expiry and are untouched, as is every other line.
    static func droppingLapsedResetGrants(from lines: [MetricLine], now: Date) -> [MetricLine] {
        lines.map { line in
            guard case .values(let label, let values, _, let expiries, _, _) = line,
                  label == resetGrantsLabel,
                  let count = values.first?.number
            else { return line }
            let live = expiries.filter { $0 > now }
            guard live.count != expiries.count else { return line }
            return resetGrantsLine(count: max(0, Int(count) - (expiries.count - live.count)), expiries: live)
        }
    }

    private static func resetDate(_ value: Any?) -> Date? {
        if let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty,
           let date = RunwayISO8601.date(from: text) {
            return date
        }
        guard let number = ProviderParse.number(value), number.isFinite else {
            return nil
        }
        let milliseconds = abs(number) < 1e10 ? number * 1000 : number
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private static func formatRateLimitMinutes(_ seconds: Int) -> String {
        guard seconds > 0 else { return "now" }
        return "\(Int(ceil(Double(seconds) / 60)))m"
    }

}

enum HTTPDateFormatter {
    static func date(from value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        return formatter.date(from: value)
    }
}

