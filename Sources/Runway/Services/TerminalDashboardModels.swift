import Foundation

public struct TerminalRefreshProgress: Equatable, Sendable {
    public let completed: Int
    public let total: Int
    public let lastFinishedTitle: String?

    public init(completed: Int, total: Int, lastFinishedTitle: String? = nil) {
        self.completed = completed
        self.total = total
        self.lastFinishedTitle = lastFinishedTitle
    }
}

public enum TerminalDisplayMode: String, Equatable, Sendable {
    case used
    case remaining

    public var label: String {
        switch self {
        case .used: "Used"
        case .remaining: "Left"
        }
    }

    public var toggled: TerminalDisplayMode {
        self == .remaining ? .used : .remaining
    }

    init(_ mode: WidgetDisplayMode) {
        self = mode == .remaining ? .remaining : .used
    }

    var widgetMode: WidgetDisplayMode {
        self == .remaining ? .remaining : .used
    }
}

public enum TerminalResetMode: String, Equatable, Sendable {
    case relative
    case absolute

    public var label: String {
        switch self {
        case .relative: "Countdown"
        case .absolute: "Exact Time"
        }
    }

    public var toggled: TerminalResetMode {
        self == .relative ? .absolute : .relative
    }

    init(_ mode: ResetDisplayMode) {
        self = mode == .absolute ? .absolute : .relative
    }

    var widgetMode: ResetDisplayMode {
        self == .absolute ? .absolute : .relative
    }
}

public enum TerminalSeverity: Equatable, Sendable {
    case normal
    case warning
    case critical
    case noData

    init(_ severity: WidgetData.MeterSeverity?) {
        switch severity {
        case .normal: self = .normal
        case .warning: self = .warning
        case .critical: self = .critical
        case nil: self = .noData
        }
    }
}

public struct TerminalDetailRow: Equatable, Sendable {
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

public struct TerminalLimitTile: Equatable, Sendable {
    public let id: String
    public let title: String
    public let valueText: String
    public let modeWord: String?
    public let fraction: Double
    public let paceTick: Double?
    public let severity: TerminalSeverity
    public let isBurningFast: Bool
    public let runOutFull: String?
    public let runOutCompact: String?
    public let timeFull: String?
    public let timeCompact: String?
    public let statusLabel: String?
    public let detailRows: [TerminalDetailRow]
    public let detailNote: String?
    public let hasData: Bool

    public init(
        id: String,
        title: String,
        valueText: String,
        modeWord: String?,
        fraction: Double,
        paceTick: Double?,
        severity: TerminalSeverity,
        isBurningFast: Bool,
        runOutFull: String?,
        runOutCompact: String?,
        timeFull: String?,
        timeCompact: String?,
        statusLabel: String?,
        detailRows: [TerminalDetailRow],
        detailNote: String?,
        hasData: Bool
    ) {
        self.id = id
        self.title = title
        self.valueText = valueText
        self.modeWord = modeWord
        self.fraction = fraction
        self.paceTick = paceTick
        self.severity = severity
        self.isBurningFast = isBurningFast
        self.runOutFull = runOutFull
        self.runOutCompact = runOutCompact
        self.timeFull = timeFull
        self.timeCompact = timeCompact
        self.statusLabel = statusLabel
        self.detailRows = detailRows
        self.detailNote = detailNote
        self.hasData = hasData
    }
}

public struct TerminalExhaustedRow: Equatable, Sendable {
    public let id: String
    public let title: String
    public let resetNote: String
    public let detailRows: [TerminalDetailRow]

    public init(id: String, title: String, resetNote: String, detailRows: [TerminalDetailRow]) {
        self.id = id
        self.title = title
        self.resetNote = resetNote
        self.detailRows = detailRows
    }
}

public struct TerminalModelSpendRow: Equatable, Sendable {
    public let model: String
    public let valueText: String
    public let share: Double

    public init(model: String, valueText: String, share: Double) {
        self.model = model
        self.valueText = valueText
        self.share = share
    }
}

public struct TerminalValueRow: Equatable, Sendable {
    public let id: String
    public let title: String
    public let primaryValue: String
    public let secondaryText: String?
    public let isZeroUsage: Bool
    public let hasData: Bool
    public let modelBreakdown: [TerminalModelSpendRow]
    public let modelSourceNote: String?
    public let expiryLabels: [String]
    public let expirySeverity: TerminalSeverity?
    public let unknownModels: [String]

    public init(
        id: String,
        title: String,
        primaryValue: String,
        secondaryText: String?,
        isZeroUsage: Bool,
        hasData: Bool,
        modelBreakdown: [TerminalModelSpendRow],
        modelSourceNote: String?,
        expiryLabels: [String],
        expirySeverity: TerminalSeverity?,
        unknownModels: [String]
    ) {
        self.id = id
        self.title = title
        self.primaryValue = primaryValue
        self.secondaryText = secondaryText
        self.isZeroUsage = isZeroUsage
        self.hasData = hasData
        self.modelBreakdown = modelBreakdown
        self.modelSourceNote = modelSourceNote
        self.expiryLabels = expiryLabels
        self.expirySeverity = expirySeverity
        self.unknownModels = unknownModels
    }
}

public struct TerminalChartPoint: Equatable, Sendable {
    public let label: String
    public let value: Double
    public let valueLabel: String

    public init(label: String, value: Double, valueLabel: String) {
        self.label = label
        self.value = value
        self.valueLabel = valueLabel
    }
}

public struct TerminalChartRow: Equatable, Sendable {
    public let id: String
    public let title: String
    public let points: [TerminalChartPoint]
    public let note: String?

    public init(id: String, title: String, points: [TerminalChartPoint], note: String?) {
        self.id = id
        self.title = title
        self.points = points
        self.note = note
    }
}

public enum TerminalItem: Equatable, Sendable {
    case limit(TerminalLimitTile)
    case exhausted(TerminalExhaustedRow)
    case value(TerminalValueRow)
    case chart(TerminalChartRow)
}

public enum TerminalSegment: Equatable, Sendable {
    case tileGrid(columns: Int, tiles: [TerminalLimitTile])
    case row(TerminalItem)
}

public struct TerminalResetCreditsBadge: Equatable, Sendable {
    public let count: Int
    public let severity: TerminalSeverity

    public init(count: Int, severity: TerminalSeverity) {
        self.count = count
        self.severity = severity
    }
}

public struct TerminalCard: Equatable, Sendable {
    public let id: String
    public let family: String
    public let title: String
    public let plan: String?
    public let isExhausted: Bool
    public let isUsable: Bool
    public let refreshedAt: Date?
    public let stalenessLabel: String?
    public let stalenessDetail: String?
    public let warning: String?
    public let message: String?
    public let onDemandResetCredits: TerminalResetCreditsBadge?
    public let alwaysSegments: [TerminalSegment]
    public let onDemandSegments: [TerminalSegment]

    public var hasOnDemandContent: Bool { !onDemandSegments.isEmpty }

    public init(
        id: String,
        family: String,
        title: String,
        plan: String?,
        isExhausted: Bool,
        isUsable: Bool,
        refreshedAt: Date?,
        stalenessLabel: String?,
        stalenessDetail: String?,
        warning: String?,
        message: String?,
        onDemandResetCredits: TerminalResetCreditsBadge?,
        alwaysSegments: [TerminalSegment],
        onDemandSegments: [TerminalSegment]
    ) {
        self.id = id
        self.family = family
        self.title = title
        self.plan = plan
        self.isExhausted = isExhausted
        self.isUsable = isUsable
        self.refreshedAt = refreshedAt
        self.stalenessLabel = stalenessLabel
        self.stalenessDetail = stalenessDetail
        self.warning = warning
        self.message = message
        self.onDemandResetCredits = onDemandResetCredits
        self.alwaysSegments = alwaysSegments
        self.onDemandSegments = onDemandSegments
    }
}

public struct TerminalSection: Equatable, Sendable {
    public let id: String
    public let family: String
    public let title: String
    public let isGroupedFamily: Bool
    public let usableCount: Int
    public let totalCount: Int
    public let cards: [TerminalCard]

    public init(
        id: String,
        family: String,
        title: String,
        isGroupedFamily: Bool,
        usableCount: Int,
        totalCount: Int,
        cards: [TerminalCard]
    ) {
        self.id = id
        self.family = family
        self.title = title
        self.isGroupedFamily = isGroupedFamily
        self.usableCount = usableCount
        self.totalCount = totalCount
        self.cards = cards
    }
}

public struct TerminalDashboardView: Equatable, Sendable {
    public let generatedAt: Date
    public let displayMode: TerminalDisplayMode
    public let resetMode: TerminalResetMode
    public let sections: [TerminalSection]

    public var allCards: [TerminalCard] { sections.flatMap(\.cards) }
    public var totalCards: Int { sections.reduce(0) { $0 + $1.totalCount } }
    public var usableCards: Int { sections.reduce(0) { $0 + $1.usableCount } }
    public var latestRefreshAt: Date? { allCards.compactMap(\.refreshedAt).max() }

    public init(
        generatedAt: Date,
        displayMode: TerminalDisplayMode,
        resetMode: TerminalResetMode,
        sections: [TerminalSection]
    ) {
        self.generatedAt = generatedAt
        self.displayMode = displayMode
        self.resetMode = resetMode
        self.sections = sections
    }
}
