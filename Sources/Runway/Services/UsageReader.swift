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

    public init(userDefaults: UserDefaults) {
        self.defaults = userDefaults
        self.providersOverride = nil
    }

    init(userDefaults: UserDefaults, providers: [ProviderRuntime]) {
        self.defaults = userDefaults
        self.providersOverride = providers
    }

    public func read(providerID requestedProviderID: String? = nil, force: Bool = false) async throws -> UsageReadResult {
        // Warm login-shell capture off-main before account discovery so CLI invocations without
        // shell exports or a persisted snapshot resolve the same homes for both identity and usage.
        // Skipped when tests inject mock providers.
        if providersOverride == nil {
            await Task.detached(priority: .userInitiated) {
                _ = LoginShellEnvironment.shared.ensureCaptured()
            }.value
        }
        let accountsStore = ProviderAccountsStore(defaults: defaults)
        let accountAssembly = providersOverride == nil
            ? await ProviderAccountAssembly.make(
                defaults: defaults,
                accountsStore: accountsStore,
                waitsForLoginShell: false
            )
            : ProviderAccountAssembly(identityKeysByCard: [:])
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
        let requestedToken = requestedProviderID?.lowercased()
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
            storageKey: "runway.layout.v1"
        ).loadProviderOrder() ?? []
        let orderedIDs = registry.orderedProviderIDs(savedOrder: savedOrder)
        let enabledOrderedIDs = orderedIDs.filter(includesProvider)
        let checkNow = Date()
        let needsRefresh = force || enabledOrderedIDs.contains { providerID in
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
            return cached == nil || staleAccountStampIDs.contains(providerID)
        }
        var snapshots = cachedSnapshots
        var warnings: [String] = []
        var errors: [String: String] = [:]

        if needsRefresh {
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
        }

        // CLI output is human-read: resolve card titles against the persisted account registry so
        // renames show, matching the app's UI and HTTP API. Injected-provider tests use their own
        // defaults suite, so this is a no-op there.
        let accountTitles = accountsStore.resolvedDisplayNamesByCardID
        let state = LocalUsageAPI.State(
            enabledOrderedIDs: enabledOrderedIDs,
            knownIDs: knownIDs,
            snapshots: snapshots,
            limitDescriptors: registry.limitDescriptorsByProvider,
            errors: errors
        )
        .resolvingDisplayNames(accountTitles)
        let path = requestedToken.map { "/v1/limits/\($0)" } ?? "/v1/limits"
        let response = LocalUsageAPI.respond(method: "GET", path: path, state: state)
        guard let data = response.body else {
            // Unreachable in practice: the token was validated above and the limits routes always
            // produce a body for a known token. Fail loudly rather than print nothing.
            throw UsageReaderError.refreshFailed(warnings.first ?? "local read produced no data")
        }
        return UsageReadResult(data: data, warnings: warnings)
    }

}
