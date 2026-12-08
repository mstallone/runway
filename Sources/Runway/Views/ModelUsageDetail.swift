import SwiftUI

/// Hover inspect card for a spend period: header with exact un-abbreviated totals and share basis,
/// a ranked list of models (name/cost, tokens/share percent, proportional share bar), and a left-
/// aligned provenance footer matching every other inspect card.
struct ModelUsageDetail: View {
    let title: String
    let breakdown: ModelUsageBreakdown

    private let density = DensitySetting.compact

    private static let width: CGFloat = 244

    var body: some View {
        let shares = Self.shares(for: breakdown.models)
        let percents = Self.wholePercents(shares)
        VStack(alignment: .leading, spacing: HoverDetailMetrics.sectionSpacing) {
            HoverDetailHeader(title: title, subtitle: Self.shareSubtitle(for: breakdown.models)) {
                exactTotalSummary
            }
            HoverDetailDivider()
            VStack(alignment: .leading, spacing: 0) {
                ForEach(breakdown.models.indices, id: \.self) { index in
                    modelRow(breakdown.models[index], share: shares[index], percent: percents[index])
                }
            }
            HoverDetailFooter(text: breakdown.sourceNote)
        }
        .padding(.horizontal, HoverDetailMetrics.horizontalPadding)
        .padding(.vertical, HoverDetailMetrics.verticalPadding)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Exact un-abbreviated period total in the header so hovering a shortened row (`$2.06K · 1.5B`)
    /// reveals full precision alongside the per-model split.
    private var exactTotalSummary: some View {
        VStack(alignment: .trailing, spacing: 0.5) {
            if let cost = breakdown.totalCostUSD {
                Text(MetricFormatter.number(cost, kind: .dollars, style: .full))
                    .font(.system(size: density.supportingPointSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .lineLimit(1)
                Text(Self.fullTokenString(breakdown.totalTokens))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                Text(Self.fullTokenString(breakdown.totalTokens))
                    .font(.system(size: density.supportingPointSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }

    /// Two text lines and the share bar: model name / cost on top, tokens / share percent beneath so
    /// each row's dollar amount pairs vertically with its percentage share.
    private func modelRow(_ model: ModelUsageEntry, share: Double, percent: Int) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.model)
                    .font(.system(size: density.supportingPointSize, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let cost = model.costUSD {
                    Text(MetricFormatter.number(cost, kind: .dollars, style: .row))
                        .font(.system(size: density.supportingPointSize, weight: .medium))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                } else {
                    Text("\u{2014}")
                        .font(.system(size: density.supportingPointSize))
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(MetricFormatter.string(
                    for: MetricValue(number: Double(model.totalTokens), kind: .count, label: "tokens"),
                    style: .row
                ))
                .monospacedDigit()
                Spacer(minLength: 8)
                Text("\(percent)%")
                    .monospacedDigit()
            }
            .font(.system(size: 9.5))
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                Capsule()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Theme.meterFill(.normal))
                            .frame(width: proxy.size.width * share)
                    }
            }
            .frame(height: 3)
            .padding(.top, 1.5)
        }
        .padding(.vertical, 2.5)
    }

    private static func fullTokenString(_ tokens: Int) -> String {
        MetricFormatter.string(
            for: MetricValue(number: Double(tokens), kind: .count, label: "tokens"),
            style: .full
        )
    }

    /// Names the share basis explicitly so the user knows whether the row percentages represent
    /// share of cost (when all listed models are priced) or share of tokens (fallback).
    static func shareSubtitle(for models: [ModelUsageEntry]) -> String {
        let allPriced = models.allSatisfy { $0.costUSD != nil }
        let costTotal = models.reduce(0.0) { $0 + ($1.costUSD ?? 0) }
        return (allPriced && costTotal > 0) ? "By Model · Cost Share" : "By Model · Token Share"
    }

    /// Share against the sum of the listed models' own (display-rounded) figures, not the spend row's
    /// `totalCostUSD` — that total is rounded per day on a different path, so using it would let the
    /// percentages drift from the numbers printed right next to them.
    ///
    /// One basis for the whole list: cost shares only when every listed model is priced — otherwise a
    /// column mixing cost shares (priced rows) with token shares (unpriced rows) would sum past 100%.
    /// With any unpriced model present, every row falls back to its token share.
    static func shares(for models: [ModelUsageEntry]) -> [Double] {
        let allPriced = models.allSatisfy { $0.costUSD != nil }
        if allPriced {
            let costTotal = models.reduce(0.0) { $0 + ($1.costUSD ?? 0) }
            if costTotal > 0 {
                return models.map { model in
                    min(max((model.costUSD ?? 0) / costTotal, 0), 1)
                }
            }
        }
        let tokenTotal = models.reduce(0) { $0 + $1.totalTokens }
        guard tokenTotal > 0 else { return models.map { _ in 0 } }
        return models.map { model in
            min(max(Double(model.totalTokens) / Double(tokenTotal), 0), 1)
        }
    }

    /// Integer percentages that always total exactly 100 (largest-remainder rounding): rounding each
    /// share independently can print a column that sums to 99 or 101, so every share is floored and
    /// the leftover points go to the rows with the biggest fractional remainders. All-zero shares
    /// (an empty period) stay all zero.
    static func wholePercents(_ shares: [Double]) -> [Int] {
        guard shares.contains(where: { $0 > 0 }) else { return shares.map { _ in 0 } }
        let raw = shares.map { $0 * 100 }
        var percents = raw.map { Int($0.rounded(.down)) }
        var leftover = 100 - percents.reduce(0, +)
        guard leftover > 0 else { return percents }
        let byRemainder = raw.indices.sorted {
            let lhs = raw[$0] - raw[$0].rounded(.down)
            let rhs = raw[$1] - raw[$1].rounded(.down)
            if lhs != rhs { return lhs > rhs }
            return $0 < $1
        }
        for index in byRemainder where leftover > 0 {
            percents[index] += 1
            leftover -= 1
        }
        return percents
    }
}
