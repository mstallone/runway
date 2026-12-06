import Foundation
import os

/// Immutable pricing snapshot combining the supplement with the LiteLLM and models.dev catalogs.
///
/// Lookup order:
/// 1. Supplement alias rules rewrite the slug to a canonical key (raw name kept as fallback).
/// 2. Supplement exact pricing (Cursor-native models).
/// 3. LiteLLM exact.
/// 4. `-fast` suffix: scale the base model by its fast multiplier, or leave unpriced if unknown.
/// 5. LiteLLM fuzzy (boundary-aware substring matching, non-fast slugs only).
/// 6. models.dev exact only (no fuzzy matching: resellers share near-identical ids with different rates).
final class ModelPricing: Sendable {
    let supplement: PricingSupplement
    /// LiteLLM `model_prices_and_context_window.json` (bundled snapshot merged with fetched data).
    let primary: PricingCatalog
    /// models.dev `api.json` — gap-filler for models LiteLLM misses (e.g. `grok-build-0.1`).
    let secondary: PricingCatalog

    /// Resolution walks every catalog entry on a fuzzy miss, so memoize per model name. Shared
    /// across threads; a pricing snapshot is immutable so entries never invalidate.
    private let memo = OSAllocatedUnfairLock<[String: ModelRates?]>(initialState: [:])

    init(supplement: PricingSupplement, primary: PricingCatalog, secondary: PricingCatalog) {
        self.supplement = supplement
        self.primary = primary
        self.secondary = secondary
    }

    static let empty = ModelPricing(supplement: PricingSupplement(), primary: PricingCatalog(), secondary: PricingCatalog())

    /// Rates for `model`, or nil when no source can price it (caller shows the unknown-model
    /// warning and counts tokens at $0).
    func resolve(model: String) -> ModelRates? {
        if let cached = memo.withLock({ $0[model] }) {
            return cached
        }
        let resolved = resolveUncached(model: model)
        memo.withLock { $0[model] = resolved }
        return resolved
    }

    /// Dollar cost of `tokens` for `model`, or nil when the model can't be priced. Aggregated sources
    /// can disable long-context tiers when they do not preserve individual request boundaries.
    func estimatedCostDollars(
        model: String,
        tokens: TokenBreakdown,
        applyLongContextRates: Bool = true
    ) -> Double? {
        guard let rates = resolve(model: model) else { return nil }
        return rates.costDollars(for: tokens, applyLongContextRates: applyLongContextRates)
    }

    private func resolveUncached(model: String) -> ModelRates? {
        let canonical = supplement.canonicalName(for: model) ?? model
        guard var rates = lookup(canonical) ?? (canonical != model ? lookup(model) : nil) else { return nil }
        // Speed-flagged logs resolve the base model, bypassing fastVariant. Keep the same
        // supplement fallback for that path, without multiplying an already-priced fast slug.
        if rates.fastMultiplier == 1, !canonical.hasSuffix("-fast"), !model.hasSuffix("-fast"),
           let multiplier = supplement.fastMultiplier(for: canonical) ?? supplement.fastMultiplier(for: model) {
            rates.fastMultiplier = multiplier
        }
        return rates
    }

    /// Consults models.dev only after the full LiteLLM lookup misses, and only by exact id.
    private func lookup(_ name: String) -> ModelRates? {
        if let entry = supplement.pricing[name] { return entry }
        if let exact = primary.findExact(name) { return exact.rates }
        if let fast = fastVariant(name) { return fast }
        if name.hasSuffix("-fast") { return secondary.findExact(name)?.rates }
        if let fuzzy = primary.findFuzzy(name) { return fuzzy.rates }
        if let exact = secondary.findExact(name) { return exact.rates }
        return nil
    }

    /// Prices `<base>-fast` slugs from their base entry when a fast multiplier is known. Returns
    /// nil when the multiplier is unknown; the caller may still accept an exact fast entry from
    /// models.dev, but never fuzzy-matches the standard-speed base rate.
    private func fastVariant(_ name: String) -> ModelRates? {
        guard name.hasSuffix("-fast") else { return nil }
        let base = String(name.dropLast("-fast".count))
        guard !base.isEmpty else { return nil }
        guard let (key, rates) = baseEntry(base) else { return nil }
        let multiplier: Double
        if rates.fastMultiplier != 1 {
            multiplier = rates.fastMultiplier
        } else if let supplementMultiplier = supplement.fastMultiplier(for: key) ?? supplement.fastMultiplier(for: base) {
            multiplier = supplementMultiplier
        } else {
            return nil
        }
        return rates.scaled(by: multiplier)
    }

    private func baseEntry(_ base: String) -> (key: String, rates: ModelRates)? {
        if let entry = supplement.pricing[base] { return (base, entry) }
        return primary.findExact(base)
            ?? primary.findFuzzy(base)
            ?? secondary.findExact(base)
    }
}
