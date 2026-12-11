import Foundation

public struct UsageReadResult: Sendable {
    public let data: Data
    public let warnings: [String]
}

public enum UsageReaderError: LocalizedError, Sendable {
    case unknownProvider(String)
    case refreshFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownProvider(let providerID):
            "Unknown provider: \(providerID)"
        case .refreshFailed(let message):
            "Refresh failed: \(message)"
        }
    }
}

/// One-shot access to the same provider cache and refresh engine used by the menu-bar app.
/// It owns no timer, local server, status item, updater, or other long-lived app service.
@MainActor
public struct UsageReader {
    private let defaults: UserDefaults
    private let providersOverride: [ProviderRuntime]?
    private let identityKeysOverride: [String: String]
    private let rejectingStampedCacheOverride: Set<String>
    private let validateAssemblyOverride: (@MainActor ([String: String], Set<String>) -> TerminalDashboardSession.AssemblyValidation)?
    private let rebuildSessionOverride: (@MainActor (_ force: Bool) async throws -> TerminalDashboardSession)?

    public init(userDefaults: UserDefaults) {
        self.defaults = userDefaults
        self.providersOverride = nil
        self.identityKeysOverride = [:]
        self.rejectingStampedCacheOverride = []
        self.validateAssemblyOverride = nil
        self.rebuildSessionOverride = nil
    }

    init(
        userDefaults: UserDefaults,
        providers: [ProviderRuntime],
        identityKeysByCard: [String: String] = [:],
        cardsRejectingAccountStampedCache: Set<String> = [],
        validateAssemblyCache: (@MainActor ([String: String], Set<String>) -> TerminalDashboardSession.AssemblyValidation)? = nil,
        rebuildSession: (@MainActor (_ force: Bool) async throws -> TerminalDashboardSession)? = nil
    ) {
        self.defaults = userDefaults
        self.providersOverride = providers
        self.identityKeysOverride = identityKeysByCard
        self.rejectingStampedCacheOverride = cardsRejectingAccountStampedCache
        self.validateAssemblyOverride = validateAssemblyCache
        self.rebuildSessionOverride = rebuildSession
    }

    public func read(providerID requestedProviderID: String? = nil, force: Bool = false) async throws -> UsageReadResult {
        let loaded = try await load(providerID: requestedProviderID, force: force, deferRefresh: false)
        let state = LocalUsageAPI.State(
            enabledOrderedIDs: loaded.enabledOrderedIDs,
            knownIDs: loaded.knownIDs,
            snapshots: loaded.snapshots,
            limitDescriptors: loaded.registry.limitDescriptorsByProvider,
            errors: loaded.errors
        )
        .resolvingDisplayNames(loaded.accountTitles)
        let path = loaded.requestedToken.map { "/v1/limits/\($0)" } ?? "/v1/limits"
        let response = LocalUsageAPI.respond(method: "GET", path: path, state: state)
        guard let data = response.body else {
            // Unreachable in practice: the token was validated above and the limits routes always
            // produce a body for a known token. Fail loudly rather than print nothing.
            throw UsageReaderError.refreshFailed(loaded.warnings.first ?? "local read produced no data")
        }
        return UsageReadResult(data: data, warnings: loaded.warnings)
    }

    public func readDashboard(
        providerID requestedProviderID: String? = nil,
        force: Bool = false,
        deferRefresh: Bool = false
    ) async throws -> TerminalDashboardSession {
        let loaded = try await load(providerID: requestedProviderID, force: force, deferRefresh: deferRefresh)
        let dataStore: WidgetDataStore
        if let refreshedStore = loaded.refreshedDataStore {
            dataStore = refreshedStore
        } else {
            let store = WidgetDataStore(
                registry: loaded.registry,
                providers: loaded.providers,
                cache: loaded.cache,
                defaults: defaults,
                isProviderEnabled: loaded.includesProvider,
                providerIdentityKeys: loaded.accountAssembly.identityKeysByCard,
                providersRejectingAccountStampedCache: loaded.accountAssembly.cardsRejectingAccountStampedCache,
                preloadedSnapshots: loaded.snapshots
            )
            store.providerErrors = loaded.errors
            dataStore = store
        }

        let persistence = LayoutPersistence(defaults: defaults, storageKey: LayoutPersistence.defaultStorageKey)
        let registryProviderIDs = loaded.registry.providers.map(\.id)
        let layout = LayoutBootstrap.load(
            registry: loaded.registry,
            persistence: persistence,
            defaults: LayoutDefaultSet(
                metricIDs: DefaultLayout.translatedForAccountCards(DefaultLayout.metricIDs, providerIDs: registryProviderIDs),
                migrationBaselineMetricIDs: DefaultLayout.migrationBaselineMetricIDs,
                pinnedMetricIDs: DefaultLayout.translatedForAccountCards(DefaultLayout.pinnedMetricIDs, providerIDs: registryProviderIDs),
                expandedMetricIDs: DefaultLayout.translatedForAccountCards(DefaultLayout.expandedMetricIDs, providerIDs: registryProviderIDs)
            )
        )

        let groups = buildProviderGroups(
            orderedProviderIDs: loaded.enabledOrderedIDs,
            registry: loaded.registry,
            placed: layout.placed,
            metricOrderByProvider: layout.metricOrderByProvider,
            expandedMetricIDs: layout.expandedMetricIDs,
            dataStore: dataStore
        )

        var customLabels: [String: String] = [:]
        for cardID in loaded.enabledOrderedIDs {
            if let label = loaded.accountsStore.record(backingCardID: cardID)?.customLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !label.isEmpty {
                customLabels[cardID] = label
            }
        }

        let familiesFilter: Set<String>? = loaded.requestedToken.map { [ProviderAccountID.family(of: $0)] }
        let validateAssemblyCache: (@MainActor ([String: String], Set<String>) -> TerminalDashboardSession.AssemblyValidation)?
        let rebuildSession: (@MainActor (_ force: Bool) async throws -> TerminalDashboardSession)?
        let hadValidAssemblyCache: Bool
        if providersOverride == nil {
            let defaultsRef = defaults
            let checkCache: @MainActor ([String: String], Set<String>) -> TerminalDashboardSession.AssemblyValidation = { currentIDs, currentRejecting in
                let persistedSnapshot = ShellEnvironmentSnapshotStore(defaults: defaultsRef).load()
                let env = ProcessEnvironmentReader(
                    launchSnapshot: { persistedSnapshot },
                    blocksOnShellCapture: false
                )
                guard let cached = AccountAssemblyCache(defaults: defaultsRef).loadValid(
                    environment: env,
                    familiesFilter: familiesFilter
                ) else {
                    return .uncached
                }
                if cached.identityKeysByCard != currentIDs || cached.cardsRejectingAccountStampedCache != currentRejecting {
                    return .changed
                }
                return .unchanged
            }
            hadValidAssemblyCache = checkCache(
                loaded.accountAssembly.identityKeysByCard,
                loaded.accountAssembly.cardsRejectingAccountStampedCache
            ) != .uncached
            validateAssemblyCache = checkCache
            rebuildSession = { rebuildForce in
                try await UsageReader(userDefaults: defaultsRef).readDashboard(
                    providerID: requestedProviderID,
                    force: rebuildForce,
                    deferRefresh: true
                )
            }
        } else {
            validateAssemblyCache = validateAssemblyOverride
            rebuildSession = rebuildSessionOverride
            hadValidAssemblyCache = validateAssemblyOverride?(
                loaded.accountAssembly.identityKeysByCard,
                loaded.accountAssembly.cardsRejectingAccountStampedCache
            ) == .unchanged
        }

        // The terminal dashboard always groups multi-account providers together, independent of the
        // menu-bar popover's `groupAccountsByProvider` preference.
        return TerminalDashboardSession(
            defaults: defaults,
            registry: loaded.registry,
            dataStore: dataStore,
            enabledOrderedIDs: loaded.enabledOrderedIDs,
            providerIdentityKeys: loaded.accountAssembly.identityKeysByCard,
            providersRejectingAccountStampedCache: loaded.accountAssembly.cardsRejectingAccountStampedCache,
            groups: groups,
            expandedMetricIDs: layout.expandedMetricIDs,
            accountTitles: loaded.accountTitles,
            customLabels: customLabels,
            groupAccountsByProvider: true,
            warnings: loaded.warnings,
            pendingRefreshProviderIDs: loaded.pendingRefreshProviderIDs,
            flushesLogScanCaches: providersOverride == nil,
            hadValidAssemblyCache: hadValidAssemblyCache,
            validateAssemblyCache: validateAssemblyCache,
            rebuildSession: rebuildSession
        )
    }

    private struct LoadedRead {
        let requestedToken: String?
        let accountsStore: ProviderAccountsStore
        let accountAssembly: ProviderAccountAssembly
        let providers: [ProviderRuntime]
        let registry: WidgetRegistry
        let knownIDs: Set<String>
        let enabledOrderedIDs: [String]
        let pendingRefreshProviderIDs: [String]
        let includesProvider: @MainActor (String) -> Bool
        let cache: ProviderSnapshotCache
        let snapshots: [String: ProviderSnapshot]
        let errors: [String: String]
        let warnings: [String]
        let accountTitles: [String: String]
        let refreshedDataStore: WidgetDataStore?
    }

    private func load(providerID requestedProviderID: String?, force: Bool, deferRefresh: Bool) async throws -> LoadedRead {
        // Pin `ShellEnvironmentSnapshotStore.launchSnapshot` to the app's `defaults` suite so
        // identity discovery and every provider's `ProcessEnvironmentReader` read the exact same
        // home overrides. Only spawn a login-shell capture when no persisted app snapshot exists yet.
        if providersOverride == nil {
            let persisted = ShellEnvironmentSnapshotStore.pinLaunchSnapshot(from: defaults)
            if persisted == nil {
                await Task.detached(priority: .userInitiated) {
                    _ = LoginShellEnvironment.shared.ensureCaptured()
                }.value
            }
        }
        let requestedToken = requestedProviderID?.lowercased()
        let familiesFilter: Set<String>? = requestedToken.map { [ProviderAccountID.family(of: $0)] }
        let accountsStore = ProviderAccountsStore(defaults: defaults)
        let accountAssembly = providersOverride == nil
            ? await ProviderAccountAssembly.make(
                defaults: defaults,
                accountsStore: accountsStore,
                waitsForLoginShell: false,
                familiesFilter: familiesFilter,
                useCache: !force
            )
            : ProviderAccountAssembly(
                identityKeysByCard: identityKeysOverride,
                cardsRejectingAccountStampedCache: rejectingStampedCacheOverride
            )
        let providers = providersOverride ?? ProviderCatalog.make(
            defaults: defaults,
            claudeCards: accountAssembly.claudeCards,
            claudeDefaultDisplayName: accountAssembly.claudeDefaultDisplayName,
            defaultClaudeExtraLogRoots: accountAssembly.defaultClaudeExtraLogRoots,
            codexCards: accountAssembly.codexCards,
            codexIdentityCache: accountAssembly.codexIdentityCache,
            // One-shot CLI exits as soon as `read` returns, so wait for Codex history in full
            // instead of leaving a background scan to be aborted on exit.
            codexLocalHistoryWait: nil
        )
        let registry = WidgetRegistry.from(providers)
        let knownIDs = Set(registry.providers.map(\.id))
        let enablement = ProviderEnablementStore(defaults: defaults)
        // A requested id names cards by plain string matching — an exact card id, or a family id
        // naming all of that family's cards — mirroring the local HTTP API exactly (see
        // `LocalUsageAPI.State.matchingCardIDs`). Never resolved from runtime state: the same
        // request names the same cards no matter who is logged in or what's enabled.
        let matchedIDs: Set<String>? = requestedToken.map { token in
            knownIDs.filter { $0 == token || ProviderAccountID.family(of: $0) == token }
        }
        if let requestedToken, let matchedIDs, matchedIDs.isEmpty {
            throw UsageReaderError.unknownProvider(requestedToken)
        }

        // On a fresh install where the menu-bar app has never seeded enablement yet, avoid probing
        // every provider on the network by running the same local-only credential check read-only.
        let unseededEnabledIDs: Set<String>?
        if matchedIDs == nil,
           enablement.enabledIDs == nil,
           enablement.knownIDs.isEmpty,
           enablement.disabledIDs.isEmpty {
            let detected = await FirstRunSeeder.detectLocalProviders(providers)
            if !detected.isEmpty {
                unseededEnabledIDs = detected
            } else {
                let fallback = FirstRunSeeder.fallbackProviderIDs.intersection(knownIDs)
                unseededEnabledIDs = fallback.isEmpty ? knownIDs : fallback
            }
        } else {
            unseededEnabledIDs = nil
        }

        let includesProvider: @MainActor (String) -> Bool = { id in
            if let matchedIDs { return matchedIDs.contains(id) }
            if let unseededEnabledIDs { return unseededEnabledIDs.contains(id) }
            return enablement.isEnabled(id)
        }
        let cache = ProviderSnapshotCache(userDefaults: defaults, allowsPersistedFreshness: true)
        let allProviderIDs = registry.providers.map(\.id)
        // The same account guard the app applies at launch: an entry that provably belongs to another
        // account (swap since it was written) is never served, and its provider counts as needing a
        // refresh even while the stale entry is TTL-fresh.
        let staleAccountStampIDs = Set(allProviderIDs.filter {
            cache.hasStaleAccountStamp(
                providerID: $0,
                currentIdentityKey: accountAssembly.identityKeysByCard[$0],
                rejectsAccountStampedCache: accountAssembly.cardsRejectingAccountStampedCache.contains($0)
            )
        })
        let cachedSnapshots = cache.loadSnapshots(providerIDs: allProviderIDs)
            .filter { providerID, _ in !staleAccountStampIDs.contains(providerID) }
        let savedOrder = LayoutPersistence(
            defaults: defaults,
            storageKey: LayoutPersistence.defaultStorageKey
        ).loadProviderOrder() ?? []
        let orderedIDs = registry.orderedProviderIDs(savedOrder: savedOrder)
        let enabledOrderedIDs = orderedIDs.filter(includesProvider)
        let checkNow = Date()
        let pendingRefreshProviderIDs = force
            ? enabledOrderedIDs
            : enabledOrderedIDs.filter { providerID in
                if staleAccountStampIDs.contains(providerID) { return true }
                let descriptors = registry.limitDescriptorsByProvider[providerID] ?? []
                let cached = cache.snapshot(providerID: providerID) { snapshot, referenceDate, defaultTTL in
                    ExhaustedPollingPolicy.effectiveTTL(
                        for: snapshot,
                        referenceDate: referenceDate,
                        descriptors: descriptors,
                        defaultTTL: defaultTTL,
                        now: checkNow
                    )
                }
                return cached == nil
            }
        let needsRefresh = !pendingRefreshProviderIDs.isEmpty
        var snapshots = cachedSnapshots
        var warnings: [String] = []
        var errors: [String: String] = [:]
        var refreshedDataStore: WidgetDataStore?

        if needsRefresh && !deferRefresh {
            let dataStore = WidgetDataStore(
                registry: registry,
                providers: providers,
                cache: cache,
                defaults: defaults,
                isProviderEnabled: includesProvider,
                // The CLI shares the app's snapshot cache, so its writes must carry the same account
                // stamp — an unstamped claude/codex entry would be discarded at the app's next launch.
                providerIdentityKeys: accountAssembly.identityKeysByCard,
                providersRejectingAccountStampedCache: accountAssembly.cardsRejectingAccountStampedCache
            )
            if let matchedIDs {
                for providerID in orderedIDs.filter(matchedIDs.contains) {
                    _ = await dataStore.refresh(providerID: providerID, force: force)
                }
            } else {
                await dataStore.refreshAll(force: force)
            }
            if providersOverride == nil {
                await PersistentJSONLScanCaches.flushPendingWrites()
            }
            snapshots = dataStore.snapshots
            errors = dataStore.providerErrors
            warnings = orderedIDs
                .compactMap { id in errors[id].map { "\(id): \($0)" } }
            refreshedDataStore = dataStore
        }

        // CLI output is human-read: resolve card titles against the persisted account registry so
        // renames show, matching the app's UI and HTTP API. Injected-provider tests use their own
        // defaults suite, so this is a no-op there.
        let accountTitles = accountsStore.resolvedDisplayNamesByCardID
        return LoadedRead(
            requestedToken: requestedToken,
            accountsStore: accountsStore,
            accountAssembly: accountAssembly,
            providers: providers,
            registry: registry,
            knownIDs: knownIDs,
            enabledOrderedIDs: enabledOrderedIDs,
            pendingRefreshProviderIDs: deferRefresh ? pendingRefreshProviderIDs : [],
            includesProvider: includesProvider,
            cache: cache,
            snapshots: snapshots,
            errors: errors,
            warnings: warnings,
            accountTitles: accountTitles,
            refreshedDataStore: refreshedDataStore
        )
    }

    /// Mirrors `LayoutStore.displayGroups(matching:)` read-only without persisting any layout changes.
    private func buildProviderGroups(
        orderedProviderIDs: [String],
        registry: WidgetRegistry,
        placed: [PlacedWidget],
        metricOrderByProvider: [String: [String]],
        expandedMetricIDs: Set<String>,
        dataStore: WidgetDataStore
    ) -> [ProviderGroup] {
        let enabledSet = Set(orderedProviderIDs)
        var widgetsByProvider: [String: [String: PlacedWidget]] = [:]
        for widget in placed {
            guard let providerID = registry.descriptor(id: widget.descriptorID)?.providerID,
                  enabledSet.contains(providerID)
            else { continue }
            if widgetsByProvider[providerID]?[widget.descriptorID] == nil {
                widgetsByProvider[providerID, default: [:]][widget.descriptorID] = widget
            }
        }

        return orderedProviderIDs.compactMap { providerID in
            guard let provider = registry.provider(id: providerID) else { return nil }
            let widgetsByDescriptor = widgetsByProvider[providerID] ?? [:]
            let metricOrder = metricOrderByProvider[providerID]
                ?? registry.descriptors(for: providerID).map(\.id)
            let placedForProvider = metricOrder.compactMap { widgetsByDescriptor[$0] }
            let sourceWidgets: [PlacedWidget]
            if !placedForProvider.isEmpty {
                sourceWidgets = placedForProvider
            } else {
                // If an explicitly requested provider had no placed widgets in layout, fall back to its
                // registry descriptors so `runway <provider>` still renders its metrics.
                sourceWidgets = registry.descriptors(for: providerID).map { PlacedWidget(descriptorID: $0.id) }
            }
            // Keep all configured widgets in the session so metrics that become applicable on a
            // later `--watch` refresh appear without restarting; `TerminalDashboardSession.buildView`
            // filters by `dataStore.isMetricApplicable` on every render.
            guard !sourceWidgets.isEmpty else { return nil }
            let always = sourceWidgets.filter { !expandedMetricIDs.contains($0.descriptorID) }
            let expanded = sourceWidgets.filter { expandedMetricIDs.contains($0.descriptorID) }
            if always.isEmpty {
                return ProviderGroup(provider: provider, alwaysShownWidgets: expanded, expandedWidgets: [])
            }
            return ProviderGroup(provider: provider, alwaysShownWidgets: always, expandedWidgets: expanded)
        }
    }

}
