import Foundation

/// One pricing source (LiteLLM or models.dev) as a flat model-key -> rates table.
/// Lookup checks exact keys first, then boundary-aware fuzzy matching across provider prefixes
/// (`xai/grok-4.3`), separator variants (`.` / `@` vs `-`), and date suffixes
/// (`claude-sonnet-4` -> `claude-sonnet-4-20250514`), without conflating numeric versions
/// (`claude-sonnet-4` never matches `claude-sonnet-4-5`).
struct PricingCatalog: Sendable, Equatable {
    var entries: [String: ModelRates]
    /// When the source published its data (informational, for logs).
    var retrievedAt: String?

    init(entries: [String: ModelRates] = [:], retrievedAt: String? = nil) {
        self.entries = entries
        self.retrievedAt = retrievedAt
    }

    func findExact(_ model: String) -> (key: String, rates: ModelRates)? {
        entries[model].map { (model, $0) }
    }

    /// Fuzzy lookup over every entry; prefers the longest matching key (then the lexicographically
    /// smallest for determinism). Only called after exact lookups miss.
    func findFuzzy(_ model: String) -> (key: String, rates: ModelRates)? {
        // A missing provider-prefixed key should keep the exact base model and its metadata,
        // rather than selecting a longer reseller key for a Pro/Mini/Lite variant.
        if let base = model.split(separator: "/").last.map(String.init), base != model {
            if let rates = entries[base] { return (base, rates) }
            let normalizedBase = Self.normalizedKey(base)
            if let key = entries.keys.filter({ Self.normalizedKey($0) == normalizedBase }).min(),
               let rates = entries[key] {
                return (key, rates)
            }
        }
        let normalizedModel = Self.normalizedKey(model)
        let modelIsBatch = model.hasSuffix(":batch")
        let modelIsFast = Self.containsKey(model.lowercased(), key: "fast")
        var best: (key: String, rates: ModelRates)?
        for (key, rates) in entries {
            // Skip keys that cannot beat the current best before running boundary matching.
            if let current = best {
                if key.count < current.key.count { continue }
                if key.count == current.key.count && key >= current.key { continue }
            }
            // Batch and fast-tier prices describe separate billing tiers, not longer spellings of the model.
            guard !key.hasSuffix(":batch") || modelIsBatch else { continue }
            guard Self.keyMatches(candidate: key, model: model, normalizedModel: normalizedModel) else { continue }
            guard modelIsFast || !Self.containsKey(key.lowercased(), key: "fast") else { continue }
            best = (key, rates)
        }
        return best
    }

    /// Merge another catalog on top of this one; `other`'s entries win per key.
    func merging(_ other: PricingCatalog) -> PricingCatalog {
        var merged = entries
        merged.merge(other.entries) { _, new in new }
        return PricingCatalog(entries: merged, retrievedAt: other.retrievedAt ?? retrievedAt)
    }
}

// MARK: - Fuzzy matching

extension PricingCatalog {
    /// Normalizes separator variants: `.` and `@` become `-` (`grok-4.3` -> `grok-4-3`).
    static func normalizedKey(_ value: String) -> String {
        guard value.contains(".") || value.contains("@") else { return value }
        return value.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "@", with: "-")
    }

    /// A candidate key matches when either string contains the other at word boundaries, on the raw
    /// or separator-normalized forms.
    static func keyMatches(candidate: String, model: String, normalizedModel: String) -> Bool {
        if containsKey(model, key: candidate) || containsKey(candidate, key: model) {
            return true
        }
        let normalizedCandidate = normalizedKey(candidate)
        return containsKey(normalizedModel, key: normalizedCandidate)
            || containsKey(normalizedCandidate, key: normalizedModel)
    }

    /// Finds `key` inside `value` only where the surrounding characters are non-alphanumeric
    /// boundaries, and the suffix does not continue a numeric version.
    static func containsKey(_ value: String, key: String) -> Bool {
        var v = value
        var k = key
        return v.withUTF8 { valueBytes in
            k.withUTF8 { keyBytes in
                guard !keyBytes.isEmpty, keyBytes.count <= valueBytes.count else { return false }
                let firstKeyByte = keyBytes[0]
                let limit = valueBytes.count - keyBytes.count
                for start in 0...limit {
                    guard valueBytes[start] == firstKeyByte else { continue }
                    if start > 0, valueBytes[start - 1].isASCIIAlphanumeric { continue }
                    var matched = true
                    for offset in 1..<keyBytes.count where valueBytes[start + offset] != keyBytes[offset] {
                        matched = false
                        break
                    }
                    guard matched else { continue }
                    if suffixAllowsMatch(key: keyBytes, value: valueBytes, suffixStart: start + keyBytes.count) {
                        return true
                    }
                }
                return false
            }
        }
    }

    private static func suffixAllowsMatch(
        key: UnsafeBufferPointer<UInt8>,
        value: UnsafeBufferPointer<UInt8>,
        suffixStart: Int
    ) -> Bool {
        guard suffixStart < value.count else { return true }
        let separator = value[suffixStart]
        if separator.isASCIIAlphanumeric { return false }
        return !suffixStartsWithNumericModelVersion(key: key, value: value, suffixStart: suffixStart)
    }

    /// Rejects matches where the suffix looks like a version continuation of a numeric key
    /// (`claude-sonnet-4` + `-5-...`), while allowing 8-digit date suffixes (`-20250514`).
    private static func suffixStartsWithNumericModelVersion(
        key: UnsafeBufferPointer<UInt8>,
        value: UnsafeBufferPointer<UInt8>,
        suffixStart: Int
    ) -> Bool {
        let dateSuffixDigits = 8
        guard let last = key.last, last.isASCIIDigit else { return false }
        let separator = value[suffixStart]
        guard separator == UInt8(ascii: "-") || separator == UInt8(ascii: ".") else {
            return false
        }
        var idx = suffixStart + 1
        var digitCount = 0
        while idx < value.count, value[idx].isASCIIDigit {
            digitCount += 1
            idx += 1
        }
        guard digitCount > 0 else { return false }
        let isDateSuffix = digitCount == dateSuffixDigits
            && (idx == value.count || !value[idx].isASCIIAlphanumeric)
        return !isDateSuffix
    }
}

private extension UInt8 {
    var isASCIIDigit: Bool { self >= UInt8(ascii: "0") && self <= UInt8(ascii: "9") }
    var isASCIIAlphanumeric: Bool {
        isASCIIDigit
            || (self >= UInt8(ascii: "a") && self <= UInt8(ascii: "z"))
            || (self >= UInt8(ascii: "A") && self <= UInt8(ascii: "Z"))
    }
}
