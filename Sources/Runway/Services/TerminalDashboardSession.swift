import Foundation

/// Read-only dashboard session returned by `UsageReader.readDashboard`, able to re-project live
/// countdowns, pacing, and display-mode toggles in memory without touching `UserDefaults` or the network.
@MainActor
public final class TerminalDashboardSession {
    enum AssemblyValidation {
        case unchanged
        case changed
        case uncached
    }

    public private(set) var warnings: [String]
    public let defaultDisplayMode: TerminalDisplayMode
    public let defaultResetMode: TerminalResetMode

    private let defaults: UserDefaults
    private var registry: WidgetRegistry
    private var dataStore: WidgetDataStore
    private var enabledOrderedIDs: [String]
    private var providerIdentityKeys: [String: String]
    private var providersRejectingAccountStampedCache: Set<String>
    private var groups: [ProviderGroup]
    private var expandedMetricIDs: Set<String>
    private var accountTitles: [String: String]
    private var customLabels: [String: String]
    private let groupAccountsByProvider: Bool
    private let flushesLogScanCaches: Bool
    private var hadValidAssemblyCache: Bool
    private let validateAssemblyCache: (@MainActor ([String: String], Set<String>) -> AssemblyValidation)?
    private let rebuildSession: (@MainActor (_ force: Bool) async throws -> TerminalDashboardSession)?
    private var lastNetworkRefreshAt: Date = Date()

    init(
        defaults: UserDefaults,
        registry: WidgetRegistry,
        dataStore: WidgetDataStore,
        enabledOrderedIDs: [String],
        providerIdentityKeys: [String: String],
        providersRejectingAccountStampedCache: Set<String>,
        groups: [ProviderGroup],
        expandedMetricIDs: Set<String>,
        accountTitles: [String: String],
        customLabels: [String: String],
        groupAccountsByProvider: Bool,
        warnings: [String],
        flushesLogScanCaches: Bool,
        hadValidAssemblyCache: Bool = false,
        validateAssemblyCache: (@MainActor ([String: String], Set<String>) -> AssemblyValidation)? = nil,
        rebuildSession: (@MainActor (_ force: Bool) async throws -> TerminalDashboardSession)? = nil
    ) {
        self.defaults = defaults
        self.registry = registry
        self.dataStore = dataStore
        self.enabledOrderedIDs = enabledOrderedIDs
        self.providerIdentityKeys = providerIdentityKeys
        self.providersRejectingAccountStampedCache = providersRejectingAccountStampedCache
        self.groups = groups
        self.expandedMetricIDs = expandedMetricIDs
        self.accountTitles = accountTitles
        self.customLabels = customLabels
        self.groupAccountsByProvider = groupAccountsByProvider
        self.warnings = warnings
        self.flushesLogScanCaches = flushesLogScanCaches
        self.hadValidAssemblyCache = hadValidAssemblyCache
        self.validateAssemblyCache = validateAssemblyCache
        self.rebuildSession = rebuildSession
        self.defaultDisplayMode = TerminalDisplayMode(dataStore.meterStyle)
        self.defaultResetMode = TerminalResetMode(dataStore.resetDisplayMode)
    }

    /// Refreshes snapshots in place when account discovery is unchanged, and rebuilds the session's
    /// account assembly before network refreshes or whenever local credentials/accounts changed.
    public func refresh(force: Bool) async -> [String] {
        let now = Date()
        if let rebuildSession {
            let validation = validateAssemblyCache?(providerIdentityKeys, providersRejectingAccountStampedCache) ?? .uncached
            let assemblyInvalidated: Bool
            switch validation {
            case .changed:
                assemblyInvalidated = true
            case .uncached:
                assemblyInvalidated = hadValidAssemblyCache
            case .unchanged:
                assemblyInvalidated = false
            }
            if force || assemblyInvalidated {
                return await rebuildAndAdopt(using: rebuildSession, force: force, now: now)
            }
        }

        // Reload the store's cache mirror from disk first so we observe snapshots written by the
        // menu-bar app and never overwrite newer peer entries with a stale session-start payload.
        dataStore.reloadCacheFromDisk()
        let freshCache = ProviderSnapshotCache(userDefaults: defaults, allowsPersistedFreshness: true)
        let staleStampIDs = Set(enabledOrderedIDs.filter { providerID in
            freshCache.hasStaleAccountStamp(
                providerID: providerID,
                currentIdentityKey: providerIdentityKeys[providerID],
                rejectsAccountStampedCache: providersRejectingAccountStampedCache.contains(providerID)
            )
        })
        let persisted = freshCache.loadSnapshots(providerIDs: enabledOrderedIDs)
            .filter { id, _ in !staleStampIDs.contains(id) }

        if !force {
            var freshIDs: Set<String> = []
            var needsNetwork = false
            for providerID in enabledOrderedIDs {
                let descriptors = registry.limitDescriptorsByProvider[providerID] ?? []
                let cached = staleStampIDs.contains(providerID)
                    ? nil
                    : freshCache.snapshot(providerID: providerID) { snapshot, referenceDate, defaultTTL in
                        ExhaustedPollingPolicy.effectiveTTL(
                            for: snapshot,
                            referenceDate: referenceDate,
                            descriptors: descriptors,
                            defaultTTL: defaultTTL,
                            now: now
                        )
                    }
                if cached != nil {
                    freshIDs.insert(providerID)
                    continue
                }
                // Don't hammer a failing provider every 60s tick; match the app's 5-minute cadence
                // while still picking up any fresh snapshot written by Runway.app in the meantime.
                if dataStore.providerErrors[providerID] != nil,
                   now.timeIntervalSince(lastNetworkRefreshAt) < RefreshSetting.interval {
                    continue
                }
                needsNetwork = true
            }
            if !needsNetwork {
                dataStore.adoptPersistedSnapshots(persisted)
                // Clear prior refresh errors only for providers with a genuinely fresh, stamp-valid snapshot.
                for id in freshIDs {
                    dataStore.providerErrors.removeValue(forKey: id)
                }
                warnings = enabledOrderedIDs.compactMap { id in dataStore.providerErrors[id].map { "\(id): \($0)" } }
                return warnings
            }
        }

        if let rebuildSession {
            return await rebuildAndAdopt(using: rebuildSession, force: force, now: now)
        }

        lastNetworkRefreshAt = now
        await dataStore.refreshAll(force: force)
        if flushesLogScanCaches {
            await PersistentJSONLScanCaches.flushPendingWrites()
        }
        warnings = enabledOrderedIDs.compactMap { id in dataStore.providerErrors[id].map { "\(id): \($0)" } }
        return warnings
    }

    private func rebuildAndAdopt(
        using rebuildSession: @MainActor (Bool) async throws -> TerminalDashboardSession,
        force: Bool,
        now: Date
    ) async -> [String] {
        do {
            let rebuilt = try await rebuildSession(force)
            self.registry = rebuilt.registry
            self.dataStore = rebuilt.dataStore
            self.enabledOrderedIDs = rebuilt.enabledOrderedIDs
            self.providerIdentityKeys = rebuilt.providerIdentityKeys
            self.providersRejectingAccountStampedCache = rebuilt.providersRejectingAccountStampedCache
            self.groups = rebuilt.groups
            self.expandedMetricIDs = rebuilt.expandedMetricIDs
            self.accountTitles = rebuilt.accountTitles
            self.customLabels = rebuilt.customLabels
            self.hadValidAssemblyCache = rebuilt.hadValidAssemblyCache
            self.lastNetworkRefreshAt = now
            self.warnings = rebuilt.warnings
            return warnings
        } catch {
            AppLog.warn(.refresh, "watch session rebuild failed: \(error.localizedDescription)")
            self.lastNetworkRefreshAt = now
            self.warnings = [error.localizedDescription]
            return warnings
        }
    }

    public func buildView(
        now: Date = Date(),
        displayMode: TerminalDisplayMode? = nil,
        resetMode: TerminalResetMode? = nil
    ) -> TerminalDashboardView {
        let activeDisplay = displayMode ?? defaultDisplayMode
        let activeReset = resetMode ?? defaultResetMode

        var resolvedCards: [ResolvedCard] = groups.map { rawGroup in
            let allWidgets = rawGroup.alwaysShownWidgets + rawGroup.expandedWidgets
            let descriptors = allWidgets.compactMap { registry.descriptor(id: $0.descriptorID) }
            let message = dataStore.usageUnavailableMessage(
                for: rawGroup.provider.id,
                placedDescriptors: descriptors
            )

            var group = rawGroup
            if message != nil {
                group = ProviderGroup(
                    provider: rawGroup.provider,
                    alwaysShownWidgets: allWidgets.filter { !expandedMetricIDs.contains($0.descriptorID) },
                    expandedWidgets: allWidgets.filter { expandedMetricIDs.contains($0.descriptorID) }
                )
            }
            group = WeeklyQuotaVisibility.filter(
                group,
                descriptor: { registry.descriptor(id: $0.descriptorID) },
                data: { widgetData(for: $0, displayMode: activeDisplay, resetMode: activeReset) }
            )

            let resolvedAlways = resolveRows(
                group.alwaysShownWidgets,
                alwaysVisible: true,
                hidingEmptyRows: message != nil,
                displayMode: activeDisplay,
                resetMode: activeReset
            )
            let resolvedExpanded = resolveRows(
                group.expandedWidgets,
                alwaysVisible: false,
                hidingEmptyRows: message != nil,
                displayMode: activeDisplay,
                resetMode: activeReset
            )
            let (alwaysRows, expandedRows) = (message == nil && resolvedAlways.isEmpty && !resolvedExpanded.isEmpty)
                ? (resolvedExpanded, [])
                : (resolvedAlways, resolvedExpanded)

            return ResolvedCard(
                group: group,
                message: message,
                isExpanded: false,
                hasExpandedContent: !expandedRows.isEmpty,
                alwaysRows: alwaysRows,
                expandedRows: expandedRows,
                condensedIDs: []
            )
        }

        let familyColumns = MeterTileLayout.limitColumnsByFamily(resolvedCards.map {
            (family: ProviderAccountID.family(of: $0.id), limits: $0.limitGridSize)
        })
        for index in resolvedCards.indices {
            resolvedCards[index].limitColumns = familyColumns[ProviderAccountID.family(of: resolvedCards[index].id)]
        }

        let rawSections = AccountCardGrouping.sections(
            resolvedCards,
            cardID: \.id,
            enabled: groupAccountsByProvider
        )

        let sections: [TerminalSection] = rawSections.map { sectionCards in
            let firstProvider = sectionCards[0].group.provider
            let family = ProviderAccountID.family(of: firstProvider.id)
            let familyName = ProviderAccountID.familyDisplayName(family) ?? firstProvider.displayName
            let isGrouped = sectionCards.count > 1
            let usableCount = sectionCards.count { AccountAvailability.isUsable($0, now: now) }

            let terminalCards = sectionCards.map { card -> TerminalCard in
                let rawDisplayName = accountTitles[card.id] ?? card.group.provider.displayName
                let cardTitle: String
                if isGrouped {
                    cardTitle = customLabels[card.id]
                        ?? AccountCardGrouping.accountTitle(displayName: rawDisplayName, familyName: familyName)
                } else {
                    cardTitle = rawDisplayName
                }

                let cardHasData = card.alwaysRows.contains { $0.data.hasData }
                    || card.expandedRows.contains { $0.data.hasData }
                let alwaysSegments = buildSegments(
                    card.alwaysRows,
                    limitColumns: card.limitColumns,
                    hasOtherData: cardHasData,
                    now: now
                )
                let onDemandSegments = buildSegments(
                    card.expandedRows,
                    limitColumns: nil,
                    hasOtherData: cardHasData,
                    now: now
                )

                let creditsBadge: TerminalResetCreditsBadge? = card.onDemandResetCredits.flatMap { credits in
                    guard let soonest = credits.soonestExpiry else { return nil }
                    let severity = WidgetData.expirySeverity(secondsRemaining: soonest.timeIntervalSince(now))
                    return TerminalResetCreditsBadge(
                        count: credits.count,
                        severity: TerminalSeverity(severity)
                    )
                }

                let staleness = dataStore.stalenessHint(for: card.id)
                let notice = dataStore.headerNotice(for: card.id)
                let warning = (card.message == nil) ? notice : nil

                return TerminalCard(
                    id: card.id,
                    family: family,
                    title: cardTitle,
                    plan: dataStore.plan(for: card.id),
                    isExhausted: AccountAvailability.isExhausted(card, now: now),
                    isUsable: AccountAvailability.isUsable(card, now: now),
                    refreshedAt: dataStore.snapshots[card.id]?.refreshedAt,
                    stalenessLabel: staleness?.label,
                    stalenessDetail: staleness?.tooltip,
                    warning: warning,
                    message: card.message,
                    onDemandResetCredits: creditsBadge,
                    alwaysSegments: alwaysSegments,
                    onDemandSegments: onDemandSegments
                )
            }

            let sectionTitle = isGrouped ? familyName : (terminalCards.first?.title ?? familyName)
            let sectionID = isGrouped ? DashboardSection.familyID(of: firstProvider.id) : firstProvider.id
            return TerminalSection(
                id: sectionID,
                family: family,
                title: sectionTitle,
                isGroupedFamily: isGrouped,
                usableCount: usableCount,
                totalCount: terminalCards.count,
                cards: terminalCards
            )
        }

        return TerminalDashboardView(
            generatedAt: now,
            displayMode: activeDisplay,
            resetMode: activeReset,
            sections: sections
        )
    }

    private func widgetData(
        for descriptor: WidgetDescriptor,
        displayMode: TerminalDisplayMode,
        resetMode: TerminalResetMode
    ) -> WidgetData {
        var data = dataStore.data(for: descriptor)
        data.displayMode = displayMode.widgetMode
        data.resetDisplayMode = resetMode.widgetMode
        return data
    }

    private func resolveRows(
        _ widgets: [PlacedWidget],
        alwaysVisible: Bool,
        hidingEmptyRows: Bool,
        displayMode: TerminalDisplayMode,
        resetMode: TerminalResetMode
    ) -> [ResolvedRow] {
        widgets.compactMap { widget in
            guard let descriptor = registry.descriptor(id: widget.descriptorID),
                  dataStore.isMetricApplicable(descriptor)
            else { return nil }
            let data = widgetData(for: descriptor, displayMode: displayMode, resetMode: resetMode)
            guard !hidingEmptyRows || data.hasData else { return nil }
            let presented = alwaysVisible
                ? WeeklyQuotaVisibility.presentation(data, descriptor: descriptor)
                : data
            return ResolvedRow(widget: widget, descriptor: descriptor, data: presented)
        }
    }

    private func buildSegments(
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

    private func makeLimitTile(_ row: ResolvedRow, now: Date) -> TerminalLimitTile {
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

    private func makeItem(_ row: ResolvedRow, now: Date) -> TerminalItem {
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
