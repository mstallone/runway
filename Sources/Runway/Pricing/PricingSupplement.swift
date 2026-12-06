import Foundation

/// Runway's own pricing feed: models that no public catalog carries (Cursor-native `auto`,
/// `composer-*`, `github_bugbot`), fast-variant multipliers the catalogs omit, and the alias rules
/// that map provider log/CSV slugs to canonical pricing keys. Ships bundled as
/// `pricing_supplement.json` and refreshes from the public update feed, so entries update without an
/// app release.
struct PricingSupplement: Sendable {
    /// Models priced directly by the supplement (highest-precedence source).
    let pricing: [String: ModelRates]
    /// Base-model -> fast-variant multiplier, for `-fast` slugs whose catalogs carry no `fast` field.
    /// Also applied to the base model's own rates, so requests flagged fast by the scanner (rather
    /// than by a `-fast` slug) bill at the fast rate.
    let fastMultipliers: [String: Double]
    let aliasRules: [AliasRule]
    let updatedAt: String?

    /// Regex slug -> canonical pricing key. Rules apply in order; first match wins.
    struct AliasRule: @unchecked Sendable {
        let pattern: NSRegularExpression
        let canonical: String
    }

    init(
        pricing: [String: ModelRates] = [:],
        fastMultipliers: [String: Double] = [:],
        aliasRules: [AliasRule] = [],
        updatedAt: String? = nil
    ) {
        self.pricing = pricing
        self.fastMultipliers = fastMultipliers
        self.aliasRules = aliasRules
        self.updatedAt = updatedAt
    }

    /// The canonical pricing key for `model` per the alias rules, or nil when no rule matches.
    func canonicalName(for model: String) -> String? {
        let range = NSRange(model.startIndex..., in: model)
        for rule in aliasRules where rule.pattern.firstMatch(in: model, range: range) != nil {
            return rule.canonical
        }
        return nil
    }

    /// Fast multiplier for a resolved base model: exact key match first, then normalized-suffix
    /// matching so dated keys (`gpt-5.5-2026-04-23`) still find their base entry.
    func fastMultiplier(for model: String) -> Double? {
        if let exact = fastMultipliers[model] { return exact }
        let normalized = PricingCatalog.normalizedKey(model)
        var best: (base: String, multiplier: Double)?
        for part in normalized.split(whereSeparator: { $0 == "/" || $0 == ":" }) {
            for (base, multiplier) in fastMultipliers {
                if Self.matchesModelSuffix(part: String(part), base: PricingCatalog.normalizedKey(base)) {
                    // Prefer GPT-5.5 over GPT-5 regardless of dictionary iteration order.
                    if let best, best.base.count > base.count
                        || (best.base.count == base.count && best.base < base) { continue }
                    best = (base, multiplier)
                }
            }
        }
        return best?.multiplier
    }

    /// `base` occurs at a `-` / start boundary in `part`, followed only by nothing, a dated
    /// snapshot (`-YYYYMMDD` or `-YYYY-MM-DD`), or a revision alias (`-v1`, `-latest`, `-preview`).
    /// Never matches sibling variants like `gpt-5-mini` or newer minor versions like `gpt-5.7`.
    private static func matchesModelSuffix(part: String, base: String) -> Bool {
        guard let range = part.range(of: base, options: .backwards) else { return false }
        if range.lowerBound > part.startIndex, part[part.index(before: range.lowerBound)] != "-" {
            return false
        }
        let suffix = part[range.upperBound...]
        if suffix.isEmpty { return true }
        guard suffix.first == "-" else { return false }
        let tail = suffix.dropFirst()
        if tail == "latest" || tail == "preview" {
            return true
        }
        if tail.first == "v", tail.count >= 2, tail.dropFirst().allSatisfy(\.isASCIIWholeDigit) {
            return true
        }
        if tail.count == 8, tail.allSatisfy(\.isASCIIWholeDigit) {
            return true
        }
        let segments = tail.split(separator: "-", omittingEmptySubsequences: false)
        return segments.count == 3
            && segments[0].count == 4 && segments[0].allSatisfy(\.isASCIIWholeDigit)
            && segments[1].count == 2 && segments[1].allSatisfy(\.isASCIIWholeDigit)
            && segments[2].count == 2 && segments[2].allSatisfy(\.isASCIIWholeDigit)
    }
}

private extension Character {
    var isASCIIWholeDigit: Bool {
        asciiValue.map { (48...57).contains($0) } ?? false
    }
}

// MARK: - JSON decoding

extension PricingSupplement {
    /// Decodes the supplement JSON (bundled resource or the public update feed). Throws on malformed
    /// JSON; individually invalid alias patterns are skipped loudly.
    static func decode(from data: Data) throws -> PricingSupplement {
        let file = try JSONDecoder().decode(SupplementFile.self, from: data)
        var pricing: [String: ModelRates] = [:]
        for (model, entry) in file.pricing {
            pricing[model] = ModelRates(
                inputPerMillion: entry.inputPerMillion,
                outputPerMillion: entry.outputPerMillion,
                cacheWritePerMillion: entry.cacheWritePerMillion ?? entry.inputPerMillion,
                cacheReadPerMillion: entry.cacheReadPerMillion ?? entry.inputPerMillion * 0.1,
                cacheReadIsExplicit: entry.cacheReadPerMillion != nil,
                // Carry the declared multiplier onto the entry itself: scanners that flag fast mode
                // on the request (Claude's `speed` field) price the base slug, never a `-fast` one.
                fastMultiplier: file.fastMultipliers?[model] ?? 1
            )
        }
        var rules: [AliasRule] = []
        for rule in file.aliasRules {
            do {
                let pattern = try NSRegularExpression(pattern: rule.pattern)
                rules.append(AliasRule(pattern: pattern, canonical: rule.canonical))
            } catch {
                AppLog.warn(.cache, "pricing supplement: invalid alias pattern '\(rule.pattern)' skipped: \(error.localizedDescription)")
            }
        }
        return PricingSupplement(
            pricing: pricing,
            fastMultipliers: file.fastMultipliers ?? [:],
            aliasRules: rules,
            updatedAt: file.updatedAt
        )
    }

    private struct SupplementFile: Decodable {
        var updatedAt: String?
        var pricing: [String: Entry]
        var fastMultipliers: [String: Double]?
        var aliasRules: [Rule]

        struct Entry: Decodable {
            var inputPerMillion: Double
            var outputPerMillion: Double
            var cacheWritePerMillion: Double?
            var cacheReadPerMillion: Double?

            enum CodingKeys: String, CodingKey {
                case inputPerMillion = "input_per_million"
                case outputPerMillion = "output_per_million"
                case cacheWritePerMillion = "cache_write_per_million"
                case cacheReadPerMillion = "cache_read_per_million"
            }
        }

        struct Rule: Decodable {
            var pattern: String
            var canonical: String
        }

        enum CodingKeys: String, CodingKey {
            case updatedAt = "updated_at"
            case pricing
            case fastMultipliers = "fast_multipliers"
            case aliasRules = "alias_rules"
        }
    }
}
