import Foundation

struct GrokMappedUsage: Equatable, Sendable {
    var lines: [MetricLine]
}

enum GrokUsageMapper {
    /// Map the credits-format billing response into the provider's remote lines: the Weekly meter
    /// plus the pay-as-you-go badge. The Weekly line is omitted (the tile reads "No data") when the
    /// account's current period isn't weekly — an account still on the old monthly-only billing has
    /// no weekly pool, and mislabeling its monthly percent would be worse than an honest blank.
    ///
    /// `remainingResets` is the dedicated `GetRemainingResets` payload (count + expiries). A
    /// usable decode appends the Rate Limit Resets row after Extra Usage, matching Codex; a
    /// missing or unusable payload omits the row rather than inventing a zero.
    static func mapCreditsConfig(
        _ response: HTTPResponse,
        remainingResets: HTTPResponse? = nil,
        now: Date = Date()
    ) throws -> GrokMappedUsage {
        try ProviderAuthRetry.requireSuccess(
            response,
            authExpired: GrokAuthError.expired,
            requestFailed: { GrokUsageError.requestFailed($0) }
        )
        let config = try GrokCreditsConfigDecoder.decode(responseBody: response.body)

        var lines: [MetricLine] = []
        if config.periodType == GrokCreditsConfigDecoder.weeklyPeriodType {
            lines.append(.progress(
                label: "Weekly limit",
                used: ProviderParse.clampPercent(config.usedPercent),
                limit: 100,
                format: .percent,
                resetsAt: config.periodEnd,
                periodDurationMs: config.periodDurationMs
            ))
        }
        // A missing `onDemandCap` means no pay-as-you-go (proto-JSON also drops a 0 cap) → the
        // Disabled badge, same as a present cap of 0. xAI reports `onDemandCap.val` in USD cents.
        let capText: String
        if config.onDemandCap > 0 {
            let cap = MetricFormatter.number(ProviderParse.centsToDollars(config.onDemandCap), kind: .dollars, style: .row)
            capText = "\(cap) cap"
        } else {
            capText = "Disabled"
        }
        lines.append(.badge(
            label: "Pay as you go",
            text: capText,
            colorHex: config.onDemandCap > 0 ? "#22c55e" : "#a3a3a3"
        ))
        if let remainingResets, let resets = GrokRemainingResetsDecoder.decode(remainingResets, now: now) {
            lines.append(.values(
                label: "Rate Limit Resets",
                values: [MetricValue(number: Double(resets.count), kind: .count, label: "available")],
                expiriesAt: resets.expiries
            ))
        }
        return GrokMappedUsage(lines: lines)
    }

    /// HTTP 412 whose JSON `error` names "no personal team" is Grok's "this principal is a team,
    /// not a personal team" signal from `GET /v1/billing?format=credits`. Auth is fine; the weekly
    /// pool and pay-as-you-go cap simply aren't on this surface. Other 412s, and a 412 whose body
    /// isn't that JSON shape, stay hard failures.
    static func isTeamBillingUnavailable(_ response: HTTPResponse) -> Bool {
        guard response.statusCode == 412,
              let body = ProviderParse.jsonObject(response.body),
              let error = body["error"] as? String
        else { return false }
        return error.localizedCaseInsensitiveContains("no personal team")
    }

    /// Notice shown when the credits endpoint refuses a team principal. This is an account type,
    /// not a transient failure: the quota rows have nothing to show, and local spend still loads.
    static let teamBillingUnavailableWarning =
        "Team accounts have no personal quota. Spend is still estimated from your Grok logs."

    static func planName(from response: HTTPResponse) -> String? {
        guard (200..<300).contains(response.statusCode),
              let body = ProviderParse.jsonObject(response.body),
              let plan = body["subscription_tier_display"] as? String
        else {
            return nil
        }
        let trimmed = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
