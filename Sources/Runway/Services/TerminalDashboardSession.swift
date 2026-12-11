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
    public private(set) var pendingRefreshProviderIDs: [String]
    public let defaultDisplayMode: TerminalDisplayMode
    public let defaultResetMode: TerminalResetMode

    public var needsInitialRefresh: Bool { !pendingRefreshProviderIDs.isEmpty }

    public var pendingRefreshTitles: [String] {
        pendingRefreshProviderIDs.map(displayTitle(for:))
    }

    /// Most recent cached `refreshedAt` among the providers currently pending refresh (`nil` when
    /// none of the pending providers have a prior cached snapshot yet).
    public var cachedLatestRefreshAt: Date? {
        pendingRefreshProviderIDs.compactMap { dataStore.snapshots[$0]?.refreshedAt }.max()
    }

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
        pendingRefreshProviderIDs: [String] = [],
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
        self.pendingRefreshProviderIDs = pendingRefreshProviderIDs
        self.flushesLogScanCaches = flushesLogScanCaches
        self.hadValidAssemblyCache = hadValidAssemblyCache
        self.validateAssemblyCache = validateAssemblyCache
        self.rebuildSession = rebuildSession
        self.defaultDisplayMode = TerminalDisplayMode(dataStore.meterStyle)
        self.defaultResetMode = TerminalResetMode(dataStore.resetDisplayMode)
    }

    /// Executes a deferred initial refresh (from `UsageReader.readDashboard(..., deferRefresh: true)`)
    /// without re-running discovery, streaming per-provider completion progress to `onProgress`.
    public func performInitialRefresh(
        force: Bool,
        onProgress: (@MainActor (TerminalRefreshProgress) -> Void)? = nil
    ) async -> [String] {
        let pendingSet = Set(pendingRefreshProviderIDs)
        let total = pendingSet.count
        var completed = 0
        await dataStore.refreshAll(force: force) { [weak self] providerID, _ in
            guard pendingSet.contains(providerID) else { return }
            completed += 1
            onProgress?(TerminalRefreshProgress(
                completed: completed,
                total: total,
                lastFinishedTitle: self?.displayTitle(for: providerID)
            ))
        }
        if flushesLogScanCaches {
            await PersistentJSONLScanCaches.flushPendingWrites()
        }
        pendingRefreshProviderIDs = []
        lastNetworkRefreshAt = Date()
        warnings = enabledOrderedIDs.compactMap { id in dataStore.providerErrors[id].map { "\(id): \($0)" } }
        return warnings
    }

    /// Refreshes snapshots in place when account discovery is unchanged, and rebuilds the session's
    /// account assembly before network refreshes or whenever local credentials/accounts changed.
    public func refresh(
        force: Bool,
        onProgress: (@MainActor (TerminalRefreshProgress) -> Void)? = nil
    ) async -> [String] {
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
                return await rebuildAndAdopt(using: rebuildSession, force: force, now: now, onProgress: onProgress)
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

        var staleTargetIDs: Set<String> = []
        if !force {
            var freshIDs: Set<String> = []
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
                staleTargetIDs.insert(providerID)
            }
            if staleTargetIDs.isEmpty {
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
            return await rebuildAndAdopt(using: rebuildSession, force: force, now: now, onProgress: onProgress)
        }

        lastNetworkRefreshAt = now
        let targetIDs = force ? Set(enabledOrderedIDs) : staleTargetIDs
        var completed = 0
        await dataStore.refreshAll(force: force) { [weak self] providerID, _ in
            guard targetIDs.contains(providerID) else { return }
            completed += 1
            onProgress?(TerminalRefreshProgress(
                completed: completed,
                total: targetIDs.count,
                lastFinishedTitle: self?.displayTitle(for: providerID)
            ))
        }
        if flushesLogScanCaches {
            await PersistentJSONLScanCaches.flushPendingWrites()
        }
        warnings = enabledOrderedIDs.compactMap { id in dataStore.providerErrors[id].map { "\(id): \($0)" } }
        return warnings
    }

    private func displayTitle(for providerID: String) -> String {
        customLabels[providerID] ?? accountTitles[providerID] ?? registry.provider(id: providerID)?.displayName ?? providerID
    }

    private func rebuildAndAdopt(
        using rebuildSession: @MainActor (Bool) async throws -> TerminalDashboardSession,
        force: Bool,
        now: Date,
        onProgress: (@MainActor (TerminalRefreshProgress) -> Void)?
    ) async -> [String] {
        do {
            let rebuilt = try await rebuildSession(force)
            if rebuilt.needsInitialRefresh {
                if let onProgress {
                    onProgress(TerminalRefreshProgress(completed: 0, total: rebuilt.pendingRefreshProviderIDs.count))
                }
                _ = await rebuilt.performInitialRefresh(force: force, onProgress: onProgress)
            }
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
            self.pendingRefreshProviderIDs = rebuilt.pendingRefreshProviderIDs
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
                let alwaysSegments = TerminalDashboardProjection.buildSegments(
                    card.alwaysRows,
                    limitColumns: card.limitColumns,
                    hasOtherData: cardHasData,
                    now: now
                )
                let onDemandSegments = TerminalDashboardProjection.buildSegments(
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
}
