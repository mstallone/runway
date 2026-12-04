import Foundation

struct CursorMappedUsage: Equatable, Sendable {
    var plan: String?
    var lines: [MetricLine]
    var lineTitles: [String: String] = [:]
}

/// Billing responses for a unified account whose Cursor, X, and Grok plans are merged.
struct CursorUnifiedBilling {
    var creditBalance: [String: Any]?
    var usageStatus: [String: Any]?
}

/// The handful of facts the three plan-usage decisions read off Cursor's untyped `usage` payload —
/// the map guards, the request-based fallback, and the generic fallback. Decoded once here so those
/// predicates can't drift apart (they steer one flow and previously spelled the same checks out
/// independently across two files).
struct CursorPlanUsageFacts {
    /// `usage.enabled` is only "off" when explicitly `false`; absent reads as enabled.
    let isEnabled: Bool
    /// A `planUsage` object is present at all.
    let hasPlanUsage: Bool
    /// `planUsage.limit`, when numeric.
    let limit: Double?
    /// `planUsage.totalPercentUsed`, when numeric.
    let totalPercentUsed: Double?
    /// Both model-pool percentages are numeric and at least one is above zero. Two zeros carry no
    /// information: legacy accounts send them as placeholders.
    let hasModelPools: Bool
    /// `spendLimitUsage.limitType`, lowercased.
    let spendLimitType: String?
    /// `spendLimitUsage.pooledLimit` (0 when absent).
    let pooledLimit: Double
    /// The plan lookup named this account "Team".
    let isTeamByName: Bool

    init(usage: [String: Any], planName: String?) {
        isTeamByName = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "team"
        isEnabled = usage["enabled"] as? Bool != false
        let planUsage = usage["planUsage"] as? [String: Any]
        hasPlanUsage = planUsage != nil
        limit = planUsage.flatMap { ProviderParse.number($0["limit"]) }
        totalPercentUsed = planUsage.flatMap { ProviderParse.number($0["totalPercentUsed"]) }
        let auto = planUsage.flatMap { ProviderParse.number($0["autoPercentUsed"]) }
        let api = planUsage.flatMap { ProviderParse.number($0["apiPercentUsed"]) }
        if let auto, let api, auto >= 0, api >= 0 {
            hasModelPools = auto > 0 || api > 0
        } else {
            hasModelPools = false
        }
        let spendLimitUsage = usage["spendLimitUsage"] as? [String: Any]
        spendLimitType = (spendLimitUsage?["limitType"] as? String)?.lowercased()
        pooledLimit = ProviderParse.number(spendLimitUsage?["pooledLimit"]) ?? 0
    }

    var hasLimit: Bool { limit != nil }
    var hasTotalUsagePercent: Bool { totalPercentUsed != nil }
    /// `planUsage` exists but carries no usable limit — the "present but unusable" state the fallbacks key on.
    var planUsageLimitMissing: Bool { hasPlanUsage && !hasLimit }
    var planUsageUnusable: Bool { !hasPlanUsage || (planUsageLimitMissing && !hasTeamModelPools) }
    /// Team account inferred from the spend-limit shape alone (independent of the plan name).
    var isTeamByShape: Bool { spendLimitType == "team" || pooledLimit > 0 }
    /// Team by plan name or by spend-limit shape.
    var isTeam: Bool { isTeamByName || isTeamByShape }
    /// Model pools on a team account: the one case where a missing dollar limit is still usable
    /// plan data. Other account types need a limit or a total percentage as before.
    var hasTeamModelPools: Bool { isTeam && hasModelPools }
    /// The generic request-based fallback trigger: an enabled account with a `planUsage` that carries
    /// neither a limit nor a total-percent figure.
    var shouldTryGenericRequestFallback: Bool {
        isEnabled && hasPlanUsage && !hasLimit && !hasTotalUsagePercent && !hasTeamModelPools
    }
}

enum CursorUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)
    case requestBasedUnavailable(String)
    case totalUsageLimitMissing
    case noActiveSubscription

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return ProviderUsageErrorText.connectionFailed
        case .invalidResponse:
            return ProviderUsageErrorText.invalidResponse
        case .requestFailed(let statusCode):
            return ProviderUsageErrorText.requestFailed(statusCode: statusCode)
        case .requestBasedUnavailable(let message):
            return message
        case .totalUsageLimitMissing:
            return "Total usage limit missing from API response."
        case .noActiveSubscription:
            return "No active Cursor subscription."
        }
    }
}

enum CursorUsageMapper {
    static let billingPeriodMs = MetricPeriod.monthMs

    /// Grok Bot is Cursor's "Sand" product, with its own weekly allowance and reset window. Pooled
    /// enterprise accounts and accounts without an included allowance have no separate personal meter.
    static func mapGrokBotUsage(_ usage: [String: Any]) -> MetricLine? {
        guard usage["usesPooledEnterpriseAllowance"] as? Bool != true,
              usage["hasNonZeroIncludedLimit"] as? Bool != false,
              usage["includedLimitZero"] as? Bool != true,
              let percent = ProviderParse.number(usage["usagePercent"]),
              percent >= 0
        else {
            return nil
        }

        let reset = (usage["nextResetTimestampUtc"] as? String).flatMap(RunwayISO8601.date(from:))
        let start = (usage["currentPeriodStart"] as? String).flatMap(RunwayISO8601.date(from:))
        let periodDurationMs: Int
        if let start, let reset, reset > start {
            periodDurationMs = Int(reset.timeIntervalSince(start) * 1000)
        } else {
            periodDurationMs = MetricPeriod.weekMs
        }

        return .progress(
            label: "Grok Bot usage",
            used: ProviderParse.clampPercent(percent),
            limit: 100,
            format: .percent,
            resetsAt: reset,
            periodDurationMs: periodDurationMs
        )
    }

    static func mapUsage(
        usage: [String: Any],
        planName: String?,
        creditGrants: [String: Any]?,
        stripeBalanceCents: Double,
        unified: CursorUnifiedBilling? = nil
    ) throws -> CursorMappedUsage {
        let facts = CursorPlanUsageFacts(usage: usage, planName: planName)
        guard facts.isEnabled,
              let planUsage = usage["planUsage"] as? [String: Any]
        else {
            throw CursorUsageError.noActiveSubscription
        }

        guard facts.hasLimit || facts.hasTotalUsagePercent || facts.hasTeamModelPools else {
            throw CursorUsageError.totalUsageLimitMissing
        }

        var lines: [MetricLine] = []
        var lineTitles: [String: String] = [:]
        if let unified {
            appendUnifiedCredits(unified.creditBalance, to: &lines)
        } else {
            appendCredits(creditGrants: creditGrants, stripeBalanceCents: stripeBalanceCents, to: &lines)
        }

        let planUsedCents = ProviderParse.number(planUsage["totalSpend"])
            ?? ((facts.limit ?? 0) - (ProviderParse.number(planUsage["remaining"]) ?? 0))
        let computedPercentUsed = facts.limit.flatMap { limit -> Double? in
            guard limit > 0 else { return nil }
            return planUsedCents / limit * 100
        } ?? 0
        let totalUsagePercent = facts.totalPercentUsed ?? computedPercentUsed

        let cycle = billingCycle(from: usage)
        let spendLimitUsage = usage["spendLimitUsage"] as? [String: Any]
        let isTeamAccount = facts.isTeam

        if isTeamAccount && facts.hasModelPools {
            // Modern Teams seats still report the old $20 allowance. Structured pool data wins;
            // never synthesize a total from stale dollars when Cursor omits totalPercentUsed.
            if let percent = facts.totalPercentUsed {
                lines.append(.progress(
                    label: "Total usage",
                    used: percent,
                    limit: 100,
                    format: .percent,
                    resetsAt: cycle.resetsAt,
                    periodDurationMs: cycle.periodDurationMs
                ))
            }
        } else if isTeamAccount {
            if let limitCents = facts.limit {
                lines.append(.progress(
                    label: "Total usage",
                    used: ProviderParse.centsToDollars(planUsedCents),
                    limit: ProviderParse.centsToDollars(limitCents),
                    format: .dollars,
                    resetsAt: cycle.resetsAt,
                    periodDurationMs: cycle.periodDurationMs
                ))
            } else if let percent = facts.totalPercentUsed {
                lines.append(.progress(
                    label: "Total usage",
                    used: percent,
                    limit: 100,
                    format: .percent,
                    resetsAt: cycle.resetsAt,
                    periodDurationMs: cycle.periodDurationMs
                ))
            } else {
                throw CursorUsageError.requestBasedUnavailable("Cursor request-based usage data unavailable. Try again later.")
            }
        } else {
            lines.append(.progress(
                label: "Total usage",
                used: totalUsagePercent,
                limit: 100,
                format: .percent,
                resetsAt: cycle.resetsAt,
                periodDurationMs: cycle.periodDurationMs
            ))
        }

        if let unified {
            appendAdditionalUsage(unified.usageStatus, to: &lines)
            return CursorMappedUsage(plan: planLabel(planName), lines: lines)
        }

        if let autoPercentUsed = ProviderParse.number(planUsage["autoPercentUsed"]) {
            lines.append(.progress(
                label: "Cursor models",
                used: autoPercentUsed,
                limit: 100,
                format: .percent,
                resetsAt: cycle.resetsAt,
                periodDurationMs: cycle.periodDurationMs
            ))
        }

        if let apiPercentUsed = ProviderParse.number(planUsage["apiPercentUsed"]) {
            lines.append(.progress(
                label: "Other models",
                used: apiPercentUsed,
                limit: 100,
                format: .percent,
                resetsAt: cycle.resetsAt,
                periodDurationMs: cycle.periodDurationMs
            ))
        }

        if let spendLimitUsage {
            let individualLimit = ProviderParse.number(spendLimitUsage["individualLimit"])
            let hasTeamSpend = facts.isTeamByShape || (ProviderParse.number(spendLimitUsage["pooledUsed"]) ?? 0) > 0
            let budget: (limit: Double, spent: [String], remaining: String?) = if let individualLimit {
                (individualLimit, hasTeamSpend ? ["individualUsed"] : ["individualUsed", "totalSpend"], "individualRemaining")
            } else if facts.pooledLimit > 0 {
                (facts.pooledLimit, ["pooledUsed"], "pooledRemaining")
            } else {
                (0, ["individualUsed", "pooledUsed", "totalSpend"], nil)
            }
            let limit = budget.limit
            let spent = onDemandSpendCents(
                reported: budget.spent.compactMap { ProviderParse.number(spendLimitUsage[$0]) },
                limit: limit,
                remaining: budget.remaining.flatMap { ProviderParse.number(spendLimitUsage[$0]) }
            )
            if limit > 0 {
                lines.append(.progress(
                    label: "On-demand",
                    used: ProviderParse.centsToDollars(spent),
                    limit: ProviderParse.centsToDollars(limit),
                    format: .dollars
                ))
            } else if spent > 0 {
                lines.append(.values(
                    label: "On-demand",
                    values: [MetricValue(number: ProviderParse.centsToDollars(spent), kind: .dollars)]
                ))
            }
            if individualLimit == nil && facts.isTeamByShape && (limit > 0 || spent > 0) {
                lineTitles["On-demand"] = "Team Spend"
            }
        }

        return CursorMappedUsage(plan: planLabel(planName), lines: lines, lineTitles: lineTitles)
    }

    private static func onDemandSpendCents(reported: [Double], limit: Double, remaining: Double?) -> Double {
        if let positive = reported.first(where: { $0 > 0 }) {
            return positive
        }
        if let remaining {
            let inferred = max(0, limit - remaining)
            if inferred > 0 { return inferred }
        }
        return reported.first ?? 0
    }

    static func mapRequestBasedUsage(
        _ usage: [String: Any]?,
        planName: String?,
        unavailableMessage: String
    ) throws -> CursorMappedUsage {
        var lines: [MetricLine] = []
        if let gpt4 = usage?["gpt-4"] as? [String: Any],
           let limit = ProviderParse.number(gpt4["maxRequestUsage"]),
           limit > 0 {
            let used = ProviderParse.number(gpt4["numRequests"]) ?? 0
            let cycleStart = (usage?["startOfMonth"] as? String).flatMap(RunwayISO8601.date(from:))
            lines.append(.progress(
                label: "Requests",
                used: used,
                limit: limit,
                format: .count(suffix: "requests"),
                resetsAt: cycleStart?.addingTimeInterval(TimeInterval(billingPeriodMs) / 1000),
                periodDurationMs: billingPeriodMs
            ))
        }

        guard !lines.isEmpty else {
            throw CursorUsageError.requestBasedUnavailable(unavailableMessage)
        }

        return CursorMappedUsage(plan: planLabel(planName), lines: lines)
    }

    static func shouldUseRequestBasedFallback(
        usage: [String: Any],
        planName: String?,
        planInfoUnavailable: Bool
    ) -> (shouldFallback: Bool, message: String) {
        let facts = CursorPlanUsageFacts(usage: usage, planName: planName)
        guard facts.isEnabled else {
            return (false, "")
        }

        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if facts.planUsageUnusable && !facts.hasTotalUsagePercent && normalizedPlan == "enterprise" {
            return (true, "Enterprise usage data unavailable. Try again later.")
        }
        if facts.planUsageUnusable && !facts.hasTotalUsagePercent && normalizedPlan == "team" {
            return (true, "Team request-based usage data unavailable. Try again later.")
        }
        if facts.planUsageUnusable && !facts.hasTotalUsagePercent && normalizedPlan.isEmpty && planInfoUnavailable {
            return (true, "Cursor request-based usage data unavailable. Try again later.")
        }

        if facts.isTeamByShape && facts.planUsageLimitMissing && !facts.hasTeamModelPools {
            return (true, "Cursor request-based usage data unavailable. Try again later.")
        }

        return (false, "")
    }

    /// Append the shared Today / Yesterday / Last 30 Days spend tiles from Cursor's CSV rows. The rows
    /// are aggregated into one local-calendar-day `DailyUsageSeries` and handed to `SpendTileMapper`
    /// — the same builder the Claude/Codex/Grok tiles use — so the output is identical apart from the
    /// source note. Cursor's costs are calculated locally from the exported token counts, so the dollar
    /// values carry the estimate icon. Callers only invoke this when the CSV fetched and parsed, so a
    /// failure appends nothing and the tiles read "No data".
    ///
    /// Model breakdown rows group by base model, not raw CSV slug: Cursor exports one slug per thinking
    /// effort / fast combination (`claude-opus-4-8-thinking-max`, `gpt-5.5-extra-high-fast`, …), and a
    /// panel of near-duplicate rows hides the actual ranking. The supplement's alias rules already
    /// collapse those slugs to a canonical pricing key, and `-fast` canonicals fold into their base, so
    /// the family comes from the same machinery that prices the row. The raw slugs survive as
    /// `variants` — the per-effort breakdown the row's tooltip shows.
    static func appendSpendLines(
        rows: [CursorUsageCSVRow],
        now: Date,
        pricing: ModelPricing,
        to lines: inout [MetricLine]
    ) -> ProviderUsageHistory {
        let calendar = Calendar.current
        var costByDay: [String: Double] = [:]
        var tokensByDay: [String: Int] = [:]
        var modelsByDay: [String: [String: ModelAccumulator]] = [:]
        // Rows no pricing source can price (nil imputed cost) are excluded from every displayed total —
        // tokens, dollars, the trend, and the model breakdown — because mixing measured tokens with
        // unpriceable ones makes the figures incoherent (a huge token count next to a dollar figure that
        // ignores it). Their model names surface only through the warning triangle: track them per day so
        // the spend tile can warn that its figures are incomplete. Only rows that actually spent tokens
        // count — a 0-token row of an unknown model changes nothing, so it isn't worth flagging.
        var unknownModelsByDay: [String: Set<String>] = [:]
        for row in rows {
            let day = DailyUsageAccumulator.dayKey(from: row.date, calendar: calendar)
            let model = row.model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let cost = row.imputedCostDollars else {
                if row.tokens.totalTokens > 0, !model.isEmpty {
                    unknownModelsByDay[day, default: []].insert(model)
                }
                continue
            }
            costByDay[day, default: 0] += cost
            tokensByDay[day, default: 0] += row.tokens.totalTokens
            let modelName = model.isEmpty ? ModelUsageEntry.unattributedModelName : model
            let family = model.isEmpty ? modelName : familyName(for: model, pricing: pricing)
            modelsByDay[day, default: [:]][family, default: ModelAccumulator()].add(
                variant: modelName,
                tokens: row.tokens.totalTokens,
                costUSD: cost
            )
        }

        // Sum raw dollars per day, then snap to whole cents once — rounding per row would accumulate
        // sub-cent drift across a busy day.
        let daily = tokensByDay.keys.sorted(by: >).map { day in
            DailyUsageEntry(
                date: day,
                totalTokens: tokensByDay[day] ?? 0,
                costUSD: ((costByDay[day] ?? 0) * 100).rounded() / 100
            )
        }
        let series = DailyUsageSeries(daily: daily)
        let modelUsage = ModelUsageSeries(daily: modelsByDay.keys.sorted(by: >).map { day in
            DailyModelUsageEntry(
                date: day,
                models: modelsByDay[day, default: [:]].map { model, accumulator in
                    accumulator.entry(model: model)
                }
            )
        })
        SpendTileMapper.appendTokenUsage(series, to: &lines, now: now, estimated: true,
                                         unknownModelsByDay: unknownModelsByDay,
                                         modelUsage: modelUsage,
                                         modelSourceNote: "From your Cursor usage export")
        // Cursor's tokens come from the server-exported usage CSV, not a local CLI log, so the trend
        // note names that source rather than the "estimated from local logs" line the log-scanning
        // providers use. Tokens are measured either way.
        SpendTileMapper.appendUsageTrend(series, to: &lines, now: now, note: "From your Cursor usage export")
        return ProviderUsageHistory(
            series: series,
            modelUsage: modelUsage,
            unknownModelsByDay: unknownModelsByDay
        )
    }

    /// The display family for a raw CSV slug: its canonical pricing key with a `-fast` suffix folded
    /// into the base (`gpt-5.5-extra-high-fast` → `gpt-5.5-fast` → `gpt-5.5`). Slugs no alias rule
    /// knows keep their raw name — a wrong guess would silently merge unrelated models.
    private static func familyName(for model: String, pricing: ModelPricing) -> String {
        let canonical = pricing.supplement.canonicalName(for: model) ?? model
        guard canonical.hasSuffix("-fast") else { return canonical }
        let base = String(canonical.dropLast("-fast".count))
        return base.isEmpty ? canonical : base
    }

    private struct ModelAccumulator {
        var tokens = 0
        var costUSD: Double?
        var variants: [String: (tokens: Int, costUSD: Double?)] = [:]

        mutating func add(variant: String, tokens: Int, costUSD: Double?) {
            self.tokens += tokens
            if let costUSD {
                self.costUSD = (self.costUSD ?? 0) + costUSD
            }
            let existing = variants[variant] ?? (0, nil)
            let combinedCost: Double? = costUSD.map { (existing.costUSD ?? 0) + $0 } ?? existing.costUSD
            variants[variant] = (existing.tokens + tokens, combinedCost)
        }

        func entry(model: String) -> ModelUsageEntry {
            // A single variant with the family's own name is not a breakdown — leave `variants` nil so
            // the hover tooltip falls back to plain figures.
            let list = variants.map { ModelUsageVariant(model: $0.key, totalTokens: $0.value.tokens, costUSD: $0.value.costUSD) }
            let isTrivial = list.count == 1 && list[0].model == model
            return ModelUsageEntry(model: model, totalTokens: tokens, costUSD: costUSD,
                                   variants: isTrivial ? nil : list)
        }
    }

    static func stripeBalanceCents(from body: [String: Any]?) -> Double {
        guard let body,
              let balance = ProviderParse.number(body["customerBalance"]),
              balance < 0
        else {
            return 0
        }
        return abs(balance)
    }

    private static func appendCredits(creditGrants: [String: Any]?, stripeBalanceCents: Double, to lines: inout [MetricLine]) {
        let hasCreditGrants = creditGrants?["hasCreditGrants"] as? Bool == true
        let grantTotalCents = hasCreditGrants ? ProviderParse.number(creditGrants?["totalCents"]) ?? 0 : 0
        let grantUsedCents = hasCreditGrants ? ProviderParse.number(creditGrants?["usedCents"]) ?? 0 : 0
        let hasValidGrantData = hasCreditGrants && grantTotalCents > 0
        let combinedTotalCents = (hasValidGrantData ? grantTotalCents : 0) + stripeBalanceCents
        let remainingCents = max(0, combinedTotalCents - (hasValidGrantData ? grantUsedCents : 0))

        guard combinedTotalCents > 0 else { return }
        lines.append(.values(
            label: "Credits",
            values: [MetricValue(number: ProviderParse.centsToDollars(remainingCents), kind: .dollars)]
        ))
    }

    /// Prepaid credit balance for a unified Cursor/X/Grok account.
    private static func appendUnifiedCredits(_ balance: [String: Any]?, to lines: inout [MetricLine]) {
        guard let balance else { return }
        let remainingCents = max(0, ProviderParse.number(balance["usdRemainingCents"]) ?? 0)
        lines.append(.values(
            label: "Credits",
            values: [MetricValue(number: ProviderParse.centsToDollars(remainingCents), kind: .dollars)]
        ))
    }

    /// Monthly additional usage past the weekly included pool on a unified account.
    private static func appendAdditionalUsage(_ status: [String: Any]?, to lines: inout [MetricLine]) {
        guard let status,
              (status["availability"] as? String ?? "available") == "available",
              let monthly = status["monthlyUsage"] as? [String: Any],
              monthly["additionalUsageOff"] as? Bool != true
        else { return }
        let limitCents = ProviderParse.number(monthly["limitCents"])
        guard limitCents != 0 else { return }
        let used = ProviderParse.centsToDollars(max(0, ProviderParse.number(monthly["usedCents"]) ?? 0))
        guard let limitCents, limitCents > 0 else {
            if used > 0 {
                lines.append(.values(label: "On-demand", values: [MetricValue(number: used, kind: .dollars)]))
            }
            return
        }
        let resetsAt = (monthly["resetsAt"] as? String).flatMap(RunwayISO8601.date(from:))
        let start = (monthly["periodStart"] as? String).flatMap(RunwayISO8601.date(from:))
        let periodMs: Int
        if let start, let resetsAt, resetsAt > start,
           let durationMs = ProviderParse.nonnegativeInt((resetsAt.timeIntervalSince(start) * 1000).rounded(.towardZero)) {
            periodMs = durationMs
        } else {
            periodMs = MetricPeriod.monthMs
        }
        lines.append(.progress(
            label: "On-demand",
            used: used,
            limit: ProviderParse.centsToDollars(limitCents),
            format: .dollars,
            resetsAt: resetsAt,
            periodDurationMs: periodMs
        ))
    }

    private static func billingCycle(from usage: [String: Any]) -> (resetsAt: Date?, periodDurationMs: Int) {
        let cycleStart = ProviderParse.number(usage["billingCycleStart"])
        let cycleEnd = ProviderParse.number(usage["billingCycleEnd"])
        guard let cycleStart,
              let cycleEnd,
              cycleEnd > cycleStart,
              let durationMs = ProviderParse.nonnegativeInt((cycleEnd - cycleStart).rounded(.towardZero))
        else {
            return (cycleEnd.map { Date(timeIntervalSince1970: $0 / 1000) }, billingPeriodMs)
        }
        return (
            Date(timeIntervalSince1970: cycleEnd / 1000),
            durationMs
        )
    }

    /// Membership values that identify an org-billed Cursor seat.
    static let orgMembershipTypes: Set<String> = ["enterprise", "team"]

    /// Plan name for request/Enterprise fallback routing. Org membership may promote the route,
    /// while personal memberships must not fill an empty `GetPlanInfo` result.
    static func routingPlanName(planInfoName: String?, membershipType: String?) -> String? {
        let membership = normalizedMembership(membershipType)
        if let membership, orgMembershipTypes.contains(membership) {
            return membership
        }
        return planInfoName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// Badge / display plan. Prefer org billing membership over `GetPlanInfo` when it still says Pro.
    static func resolvedPlanName(planInfoName: String?, membershipType: String?) -> String? {
        let membership = normalizedMembership(membershipType)
        let planInfo = planInfoName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let membership, orgMembershipTypes.contains(membership),
           planInfo == nil || ["pro", "pro plan"].contains(planInfo?.lowercased() ?? "") {
            return membership
        }
        return planInfo ?? membership
    }

    static func resolvedPlanLabel(planInfoName: String?, membershipType: String?) -> String? {
        planLabel(resolvedPlanName(planInfoName: planInfoName, membershipType: membershipType))
    }

    /// Prefer local org membership when present; otherwise take a live org membership from
    /// `usage-summary` over a stale local personal membership.
    static func preferredMembership(local: String?, summary: String?) -> String? {
        let localMembership = normalizedMembership(local)
        let summaryMembership = normalizedMembership(summary)
        if let localMembership, orgMembershipTypes.contains(localMembership) {
            return localMembership
        }
        if let summaryMembership, orgMembershipTypes.contains(summaryMembership) {
            return summaryMembership
        }
        return localMembership ?? summaryMembership
    }

    private static func normalizedMembership(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
    }

    static func planLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.titleCased(separator: \.isWhitespace)
    }
}
