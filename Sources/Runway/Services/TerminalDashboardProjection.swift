import Foundation

/// Pure projection helpers turning resolved dashboard rows into terminal segments, tiles, and items.
@MainActor
enum TerminalDashboardProjection {
    static func buildSegments(
        _ rows: [ResolvedRow],
        limitColumns: Int?,
        hasOtherData: Bool,
        now: Date
    ) -> [TerminalSegment] {
        MeterTileLayout.segments(rows, data: \.data, limitColumns: limitColumns, hasOtherData: hasOtherData).map { segment in
            switch segment {
            case .grid(let grid):
                let tiles = grid.tiles.map { makeLimitTile($0, now: now) }
                return .tileGrid(columns: grid.columns, tiles: tiles)
            case .row(let row):
                return .row(makeItem(row, now: now))
            }
        }
    }

    private static func makeLimitTile(_ row: ResolvedRow, now: Date) -> TerminalLimitTile {
        let data = row.data
        let state = data.meterState(now: now)
        let reading = data.limitReading
        let runOut = data.tileRunOut(for: state, now: now)
        let timeLabel = data.tileTimeLabel(now: now)
        let detail = data.tileDetail(for: state, now: now)
        let isBurningFast: Bool
        if case .runningOut = state {
            isBurningFast = true
        } else {
            isBurningFast = false
        }
        return TerminalLimitTile(
            id: row.descriptor.id,
            title: data.title,
            valueText: reading.value,
            modeWord: reading.word,
            fraction: data.fraction,
            paceTick: data.paceTick(for: state, now: now),
            severity: TerminalSeverity(state.severity),
            isBurningFast: isBurningFast,
            runOutFull: runOut?.full,
            runOutCompact: runOut?.compact,
            timeFull: timeLabel?.full,
            timeCompact: timeLabel?.compact,
            statusLabel: detail?.status?.label,
            detailRows: detail?.rows.map { TerminalDetailRow(label: $0.label, value: $0.value) } ?? [],
            detailNote: detail?.note,
            hasData: data.hasData
        )
    }

    private static func makeItem(_ row: ResolvedRow, now: Date) -> TerminalItem {
        let data = row.data
        if let exhaustedTitle = data.exhaustedWeeklyTitle {
            let detail = data.exhaustedWeeklyDetail(now: now)
            return .exhausted(
                TerminalExhaustedRow(
                    id: row.descriptor.id,
                    title: exhaustedTitle,
                    resetNote: data.exhaustedWeeklyResetNote(now: now),
                    detailRows: detail?.rows.map { TerminalDetailRow(label: $0.label, value: $0.value) } ?? []
                )
            )
        }
        if data.isChart, data.hasData {
            return .chart(
                TerminalChartRow(
                    id: row.descriptor.id,
                    title: data.title,
                    points: data.chartPoints.map { point in
                        let label = point.valueLabel ?? MetricFormatter.number(point.value, kind: .count, style: .row)
                        return TerminalChartPoint(label: point.label, value: point.value, valueLabel: label)
                    },
                    note: data.chartNote
                )
            )
        }

        let breakdownRows: [TerminalModelSpendRow]
        let sourceNote: String?
        if let breakdown = data.modelBreakdown, !breakdown.models.isEmpty {
            let totalCost = breakdown.totalCostUSD ?? 0
            let useCost = totalCost > 0
            let denominator = useCost
                ? totalCost
                : Double(max(1, breakdown.totalTokens))
            breakdownRows = breakdown.models.map { entry in
                let share: Double
                let formattedValue: String
                if useCost, let cost = entry.costUSD {
                    share = min(max(cost / denominator, 0), 1)
                    let costStr = MetricFormatter.number(cost, kind: .dollars, style: .row)
                    let tokStr = MetricFormatter.number(Double(entry.totalTokens), kind: .count, style: .row)
                    formattedValue = entry.totalTokens > 0 ? "\(costStr) · \(tokStr)" : costStr
                } else {
                    share = min(max(Double(entry.totalTokens) / denominator, 0), 1)
                    formattedValue = "\(MetricFormatter.number(Double(entry.totalTokens), kind: .count, style: .row)) tokens"
                }
                return TerminalModelSpendRow(model: entry.model, valueText: formattedValue, share: share)
            }
            sourceNote = breakdown.sourceNote
        } else {
            breakdownRows = []
            sourceNote = nil
        }

        let expiryLabels: [String] = data.expiriesAt.sorted().compactMap { date in
            Formatters.whenLabel(at: date, mode: data.resetDisplayMode, now: now).map { label in
                data.resetDisplayMode == .relative && label != Formatters.imminent ? "in \(label)" : label
            }
        }

        let secondary = data.unboundedSubtitle
            ?? (data.isZeroUsage && data.isUsagePeriod ? "No usage in this period" : nil)

        return .value(
            TerminalValueRow(
                id: row.descriptor.id,
                title: data.title,
                primaryValue: data.unboundedDetail,
                secondaryText: secondary,
                isZeroUsage: data.isZeroUsage,
                hasData: data.hasData,
                modelBreakdown: breakdownRows,
                modelSourceNote: sourceNote,
                expiryLabels: expiryLabels,
                expirySeverity: data.expirySeverity(now: now).map { TerminalSeverity($0) },
                unknownModels: data.unknownModels
            )
        )
    }
}
