import SwiftUI

/// Hover inspect card for a Usage Trend row: shared header naming the metric ("Daily tokens") with
/// a zero-jitter two-line readout (peak day by default, hovered day while scrubbing), interactive
/// bar chart, date/average axis, and left-aligned provenance footer.
struct UsageTrendDetail: View {
    let title: String
    let points: [MetricChartPoint]
    let note: String?

    @State private var activeIndex: Int?

    private let density = DensitySetting.compact
    private static let chartHeight: CGFloat = 56
    private static let width: CGFloat = 236

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HoverDetailHeader(title: title, subtitle: "Daily Tokens") {
                readoutView
            }
            HoverDetailDivider()
            chart
            axis
            if let note, !note.isEmpty {
                HoverDetailFooter(text: note)
            }
        }
        .padding(.horizontal, HoverDetailMetrics.horizontalPadding)
        .padding(.vertical, HoverDetailMetrics.verticalPadding)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        // A refresh can replace `points` while the card is open; drop the selection so the highlight
        // and readout never point at a day that shifted out from under the cursor.
        .onChange(of: points) { activeIndex = nil }
    }

    /// Fixed two-line trailing readout: value on line 1, day label on line 2 (`Peak · Mar 12` at
    /// rest, `Mar 14` while scrubbing) so hovering bars causes zero vertical layout shift.
    private var readoutView: some View {
        let readout = Self.readout(for: points, activeIndex: activeIndex)
        return VStack(alignment: .trailing, spacing: 0.5) {
            Text(readout.value)
                .font(.system(size: density.supportingPointSize, weight: .semibold))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
            Text(readout.caption)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var chart: some View {
        let maxValue = max(1, points.map(\.value).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(points.indices, id: \.self) { index in
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.chartHeight)
                    // Full column is the hover target so even short bars are easy to scrub.
                    .overlay(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(Theme.meterFill(.normal))
                            .frame(height: barHeight(points[index].value, max: maxValue))
                            .opacity(activeIndex == nil || activeIndex == index ? 1 : 0.35)
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active = phase { activeIndex = index }
                    }
            }
        }
        .frame(height: Self.chartHeight)
        // Clear the selection when the cursor leaves the bars for the header/axis/footer so the
        // readout falls back to the peak instead of freezing on the last hovered bar.
        .onContinuousHover { phase in if case .ended = phase { activeIndex = nil } }
        .animation(.easeOut(duration: 0.12), value: activeIndex)
    }

    private var axis: some View {
        HStack(spacing: 6) {
            Text(points.first?.label ?? "")
            Spacer(minLength: 4)
            if let average = Self.dailyAverageLabel(for: points) {
                Text(average)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            Text(points.last?.label ?? "")
        }
        .font(.system(size: 10))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private func barHeight(_ value: Double, max maxValue: Double) -> CGFloat {
        guard value > 0 else { return 2 }
        return max(Self.chartHeight * 0.06, Self.chartHeight * min(1, value / maxValue))
    }

    /// Resolved two-line readout for the header: the hovered day, or the peak day at rest.
    static func readout(for points: [MetricChartPoint], activeIndex: Int?) -> (value: String, caption: String) {
        if let activeIndex, points.indices.contains(activeIndex) {
            return (points[activeIndex].readout, points[activeIndex].label)
        }
        if let peak = points.max(by: { $0.value < $1.value }) {
            return (peak.readout, "Peak · \(peak.label)")
        }
        return ("", "")
    }

    /// Compact daily average across the displayed window (e.g. `Avg 4.1M/day`), or `nil` when empty.
    static func dailyAverageLabel(for points: [MetricChartPoint]) -> String? {
        guard !points.isEmpty else { return nil }
        let total = points.reduce(0.0) { $0 + $1.value }
        guard total > 0 else { return nil }
        let avg = total / Double(points.count)
        let formatted = MetricFormatter.number(avg, kind: .count, style: .row)
        return "Avg \(formatted)/day"
    }
}
