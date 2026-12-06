import Foundation

/// Codex-specific request pricing shared by native rollout logs and supplementary agents. The public
/// pricing catalogs provide base model rates, but Codex also has provider-specific long-context,
/// prompt-cache, and priority-tier rules that must be applied consistently regardless of which local
/// tool produced the request.
enum CodexUsagePricing {
    static let autoReviewModel = "codex-auto-review"
    /// OpenAI made Codex auto-review free for ChatGPT users starting 2026-10-06 00:00 UTC.
    static let autoReviewFreeSince = Date(timeIntervalSince1970: 1_791_244_800)

    static func isFreeAutoReview(model: String, timestamp: Date) -> Bool {
        model == autoReviewModel && timestamp >= autoReviewFreeSince
    }

    /// Everything Codex pricing derives from the model slug alone, resolved once so a scanner pricing
    /// thousands of requests does not re-walk the supplement's alias rules per row.
    struct Prepared: Sendable {
        /// Base rates with Codex's long-context, cache, and priority adjustments already applied.
        var rates: ModelRates
        var fastTier: Bool
    }

    /// The catalog lookup Codex layers its rules on. `rates` is nil when the model cannot be priced;
    /// the other fields stay meaningful so callers can still inspect the resolved slug.
    struct RateResolution {
        var rates: ModelRates?
        /// The unscaled base model whose name selects Codex's long-context and priority rules.
        var rateModel: String
        var isFastAlias: Bool
        /// The unscaled base entry existed, so the Codex multiplier can be applied to it exactly once.
        var hasBaseRates: Bool
    }

    /// Codex speed is a provider tier, not Cursor's `-fast` price variant. Resolve a fast alias through
    /// its unscaled base rates so the Codex multiplier applies once; if a fast-only model has no base
    /// entry, its already-scaled rate is retained and no second multiplier is applied.
    static func resolveRates(pricing: ModelPricing, model: String) -> RateResolution {
        let canonicalModel = pricing.supplement.canonicalName(for: model) ?? model
        let isFastAlias = canonicalModel.hasSuffix("-fast")
        let rateModel = isFastAlias ? String(canonicalModel.dropLast("-fast".count)) : canonicalModel
        let baseRates = pricing.resolve(model: rateModel)
        return RateResolution(
            rates: baseRates ?? pricing.resolve(model: model),
            rateModel: rateModel,
            isFastAlias: isFastAlias,
            hasBaseRates: baseRates != nil
        )
    }

    /// Resolves the model once. Callers pricing many requests should hold the result and reuse it
    /// rather than calling `estimatedCost` per request.
    static func prepare(pricing: ModelPricing, model: String) -> Prepared? {
        let resolution = resolveRates(pricing: pricing, model: model)
        guard let rates = resolution.rates else { return nil }
        return Prepared(
            rates: adjusted(rates, model: resolution.rateModel),
            fastTier: resolution.isFastAlias && resolution.hasBaseRates
        )
    }

    /// Prices an already normalized request. Unlike native Codex rollout events, `tokens.input` here
    /// is non-cached input; cache reads/writes are disjoint buckets in `TokenBreakdown`.
    static func estimatedCost(pricing: ModelPricing, model: String, tokens: TokenBreakdown) -> Double? {
        guard let prepared = prepare(pricing: pricing, model: model) else { return nil }
        return cost(prepared: prepared, tokens: tokens)
    }

    static func cost(prepared: Prepared, tokens: TokenBreakdown) -> Double {
        var pricedTokens = tokens
        pricedTokens.isFast = prepared.fastTier
        return prepared.rates.costDollars(for: pricedTokens)
    }

    /// Precomputes the adjusted Codex rates for a resolved model + tier so hot aggregation loops
    /// avoid re-running `adjusted(...)` and `datedBaseModel(...)` on every event.
    static func prepared(
        rates: ModelRates, model: String, fastTier: Bool, ultrafastTier: Bool = false
    ) -> Prepared {
        Prepared(
            rates: adjusted(rates, model: model, ultrafastTier: ultrafastTier),
            fastTier: fastTier || ultrafastTier
        )
    }

    /// Lower-level entry point for the native scanner, which resolves its own rates so it can carry
    /// the per-event priority flag from the session log. Ultrafast is a separate tier with its own
    /// multiplier where OpenAI publishes one; other models bill it at their fast rate.
    static func cost(
        rates: ModelRates, tokens: TokenBreakdown, model: String, fastTier: Bool, ultrafastTier: Bool = false
    ) -> Double {
        cost(
            prepared: prepared(rates: rates, model: model, fastTier: fastTier, ultrafastTier: ultrafastTier),
            tokens: tokens
        )
    }

    /// Applies every model-derived Codex adjustment in one pass so the slug is normalized once.
    private static func adjusted(_ rates: ModelRates, model: String, ultrafastTier: Bool = false) -> ModelRates {
        let base = datedBaseModel(model)
        var effective = rates
        if hasLongContextTier(base: base) {
            effective.inputAbove200kPerMillion = rates.inputPerMillion * 2
            effective.outputAbove200kPerMillion = rates.outputPerMillion * 1.5
            effective.cacheReadAbove200kPerMillion = rates.cacheReadPerMillion * 2
            effective.longContextThresholdTokens = 272_000
        }
        // Either the model publishes no cache discount at all, or the catalog gave no explicit
        // cache-read rate. Both mean cached input is estimated at the full input rate.
        if hasNoCacheDiscount(base: base) || !rates.cacheReadIsExplicit {
            effective.cacheReadPerMillion = effective.inputPerMillion
            effective.cacheReadAbove200kPerMillion = effective.inputAbove200kPerMillion
        }
        let priority = priorityMultiplier(base: base, rates: rates)
        effective.fastMultiplier = ultrafastTier ? ultrafastMultiplier(base: base) ?? priority : priority
        return effective
    }

    private static func priorityMultiplier(base: String, rates: ModelRates) -> Double {
        switch base {
        case "gpt-5.5", "gpt-5.5-pro": return 2.5
        case "gpt-5.4", "gpt-5.4-pro",
             "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-6-astra": return 2
        default: return rates.fastMultiplier == 1 ? 2 : rates.fastMultiplier
        }
    }

    /// OpenAI publishes Ultrafast rates for GPT-6 Astra only: 6x standard, at both context tiers
    /// (developers.openai.com/api/docs/pricing).
    private static func ultrafastMultiplier(base: String) -> Double? {
        base == "gpt-6-astra" ? 6 : nil
    }

    private static func hasNoCacheDiscount(base: String) -> Bool {
        switch base {
        case "gpt-5.4-pro", "gpt-5.5-pro": return true
        default: return false
        }
    }

    /// OpenAI bills these models' whole request at 2x input and cache read and 1.5x output once the
    /// prompt passes 272k tokens (developers.openai.com/api/docs/pricing). The tier is derived from
    /// the resolved base rates, so a repricing or promotion in the catalogs carries through.
    private static func hasLongContextTier(base: String) -> Bool {
        switch base {
        case "gpt-5.4", "gpt-5.4-pro", "gpt-5.5", "gpt-5.5-pro",
             "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
             "gpt-6-astra", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-luna": return true
        default: return false
        }
    }

    /// Strips a trailing `-YYYY-MM-DD` or `-YYYYMMDD` snapshot suffix. Runs for every priced request,
    /// so it inspects characters directly instead of compiling a regex per call.
    static func datedBaseModel(_ model: String) -> String {
        // "-YYYY-MM-DD" then "-YYYYMMDD"; "d" marks a digit, "-" a literal dash.
        for pattern in ["-dddd-dd-dd", "-dddddddd"] where model.count > pattern.count {
            let suffix = model.suffix(pattern.count)
            let matches = zip(suffix, pattern).allSatisfy { character, token in
                token == "d" ? character.isNumber : character == token
            }
            if matches { return String(model.dropLast(pattern.count)) }
        }
        return model
    }
}
