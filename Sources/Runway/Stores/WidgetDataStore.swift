import Foundation
import Observation

/// A compact staleness hint for a provider's on-screen snapshot. `label` is a short, fixed word
/// ("Outdated") that stays narrow next to long plan names like "Super Grok Heavy", while the precise
/// age lives in `tooltip` ("Last updated 3h 12m ago"), revealed on hover.
struct StalenessHint: Equatable {
    let label: String
    let tooltip: String
}

@MainActor
@Observable
final class WidgetDataStore {
    private let registry: WidgetRegistry
    private let providersByID: [String: ProviderRuntime]
    private let cache: ProviderSnapshotCache
    private let defaults: UserDefaults
    /// Whether a provider is currently enabled. Injected so the store consults the single
    /// `ProviderEnablementStore` without owning it; defaults to "all enabled" for tests and previews.
    private let isProviderEnabled: @MainActor (String) -> Bool
    /// The user's widget order (already enablement-filtered) that drives the menu-bar value. Injected
    /// so the store reads `LayoutStore.visiblePlaced` without owning it; defaults to registry order.
    private let orderedDescriptors: @MainActor () -> [WidgetDescriptor]
    /// Clock for the failure-backoff window. Injected so tests can advance time deterministically.
    private let now: () -> Date
    /// Monotonic clock for refresh durations, kept separate from wall time so a clock adjustment cannot
    /// produce a negative or wildly inflated provider timing. Tests inject exact ticks.
    private let monotonicNow: () -> TimeInterval
    /// Default ceiling for one provider's `refresh()` (overridable via `ProviderRuntime.refreshTimeout`).
    static let defaultProviderRefreshTimeout: TimeInterval = 150
    /// Hard ceiling for interactive hidden-account preparation (guards against stalled Keychain prompts).
    static let defaultInteractivePreparationTimeout: TimeInterval = 150
    private let interactivePreparationTimeout: TimeInterval
    /// Providers whose timed-out refresh is still running detached. Blocks overlapping attempts on
    /// the same runtime and clears only when the straggler exits.
    private var hungRefreshProviderIDs: Set<String> = []
    /// Quota-notification preferences; `nil` disables notifications.
    private let notificationSettings: (@MainActor () -> NotificationSettingsStore)?
    /// Card ID to launch-resolved account identity key, used to stamp cache writes and reject stale
    /// snapshots after an account swap.
    private let providerIdentityKeys: [String: String]
    /// Runtime cards whose current source cannot inherit a snapshot stamped by a prior account.
    private let providersRejectingAccountStampedCache: Set<String>
    /// Live display-name resolver for renamed account cards; falls back to the baked name when `nil`.
    private let resolveDisplayName: (@MainActor (String) -> String?)?
    /// Milestone delivery callback returning whether the notification was authorized and scheduled.
    private let postNotification: @MainActor (String, String, String, String) async -> Bool

    private static let meterStyleKey = "meterStyle"
    private static let resetDisplayModeKey = "resetDisplayMode"
    private static let alwaysShowPacingKey = "alwaysShowPacing"
    /// Minimum delay before automatically re-probing a failed provider (shorter than the periodic
    /// interval to suppress wake-burst loops; bypassed by manual `force` refresh).
    private static let failureRetryBackoff: TimeInterval = 60
    private static let slowProviderRefreshThreshold: TimeInterval = 10

    /// Rendered snapshots consumed by every UI/API surface. Equal to `localSnapshots` when iCloud sync
    /// is off; machine-local history rows are rebuilt from the union while sync is on.
    var snapshots: [String: ProviderSnapshot] = [:] {
        didSet { invalidateResolvedDataCache() }
    }
    /// Last-good snapshots produced on this Mac. These alone are cached and exported to iCloud, so a
    /// peer contribution can never echo back out and multiply on the next device.
    private(set) var localSnapshots: [String: ProviderSnapshot] = [:]
    /// Cached credits remain visible at launch, but cannot trigger new alerts until revalidated.
    private var providersRefreshedThisLaunch: Set<String> = []
    var refreshingProviderIDs: Set<String> = []
    /// Wall-clock time the most recent full refresh pass finished. Together with the chosen refresh
    /// cadence it drives the dashboard footer's live "Next update in …" countdown, so the footer reflects
    /// the real schedule instead of a hardcoded value. `nil` until the first pass completes.
    var lastRefreshAt: Date?
    /// Latest refresh error per provider (e.g. "Not logged in. Run `codex` to authenticate."). Set when
    /// a refresh comes back as an error snapshot, cleared on the next successful one. The dashboard
    /// renders it as a warning indicator beside the provider name; the last good snapshot keeps
    /// displaying (stale-while-revalidate) instead of being replaced by dead "No data" rows.
    var providerErrors: [String: String] = [:]
    private var providerLoginFailures: Set<String> = []
    /// The providers whose current `providerErrors` entry is the neutral connect prompt (a
    /// credential exists but hasn't been loaded this process) rather than a real failure. The
    /// dashboard renders those with the Connect affordance instead of the warning treatment.
    /// Maintained strictly alongside `providerErrors`: membership without an error entry is
    /// meaningless and never happens.
    var providerConnectPrompts: Set<String> = []

    /// Per-provider earliest next-probe time after a failure (see `failureRetryBackoff`). Not part of
    /// observable UI state, so it's excluded from `@Observable` tracking.
    @ObservationIgnored private var failureRetryAfter: [String: Date] = [:]

    /// Owns the quota pace-notification subsystem (dedup state, fire/deliver decision, trace). This store
    /// just gathers each pass's enabled bounded metrics and delegates.
    @ObservationIgnored private let notificationEvaluator = QuotaNotificationEvaluator()

    /// Fires when this Mac's publishable sync state changes: refreshed usage history or a provider
    /// error transition (the synced snapshot carries `providerErrors`, so failures must publish
    /// too). Wired by `ICloudUsageSyncStore`; debounced there so a concurrent provider batch
    /// produces one write.
    @ObservationIgnored var onLocalStateChanged: (@MainActor () -> Void)?
    /// One-time user-attended preparation for hidden credential-backed accounts. The provider-id set
    /// makes applicability explicit: disabling that provider family must also disable its secret reads.
    @ObservationIgnored private var interactiveRefreshPreparationProviderIDs: Set<String> = []
    @ObservationIgnored private var makeInteractiveRefreshPreparationTask: (@MainActor () -> Task<Bool, Never>?)?
    @ObservationIgnored private var interactiveRefreshPrepared = false
    @ObservationIgnored private var interactivePreparationFlight: Task<Bool, Never>?
    @ObservationIgnored private var interactivePreparationGeneration = 0
    @ObservationIgnored private var interactivePreparationStragglerActive = false
    /// Included in the footer's global refresh state so a pending Keychain approval is visible and
    /// repeated clicks cannot launch another Refresh All while the bounded preparation is active.
    private(set) var isPreparingInteractiveRefresh = false
    /// Readable (not writable) so the sync tests can assert what peers actually contribute.
    @ObservationIgnored private(set) var peerHistoryDocuments: [UsageHistoryDocument] = []
    /// Non-zero while `refreshAll` is coalescing per-provider completion work into short debounced
    /// rebuilds plus one batch-end rebuild + cache persist. Plain counters — everything here is
    /// MainActor-serialized.
    @ObservationIgnored private var snapshotRebuildDeferrals = 0
    @ObservationIgnored private var pendingSnapshotRebuild = false
    /// The in-flight debounce for mid-batch publishing; see `requestSnapshotRebuild`.
    @ObservationIgnored private var coalescedRebuildTask: Task<Void, Never>?
    /// Accounts synced from other Macs with no local card, surfaced only in Total Spend.
    private(set) var remoteOnlySpend: [(provider: Provider, snapshot: ProviderSnapshot)] = []

    /// Lazily populated O(1) label index and resolved `WidgetData` cache for `data(for:)`.
    /// Invalidated whenever `snapshots` or display mode settings change.
    @ObservationIgnored private var lineLookupByProvider: [String: [String: MetricLine]] = [:]
    @ObservationIgnored private var resolvedDataCache: [String: WidgetData] = [:]

    /// Global meter style: whether every bounded tile (and the menu-bar value) renders as "used" or
    /// "left/remaining". Persisted so the choice survives relaunch; defaults to `.remaining`.
    var meterStyle: WidgetDisplayMode {
        didSet {
            defaults.set(meterStyle.rawValue, forKey: Self.meterStyleKey)
            resolvedDataCache.removeAll(keepingCapacity: true)
        }
    }

    /// Global reset-countdown format: relative ("Resets in 4d 17h") or absolute ("Resets tomorrow at
    /// 9:00 AM"). Persisted across relaunch; defaults to `.relative`. Toggled by clicking a reset label.
    var resetDisplayMode: ResetDisplayMode {
        didSet {
            defaults.set(resetDisplayMode.rawValue, forKey: Self.resetDisplayModeKey)
            resolvedDataCache.removeAll(keepingCapacity: true)
        }
    }

    /// Global "always show pacing" opt-in: when on, on-track rows surface their pace projection (the
    /// blue/healthy row gains its "~N% left at reset" copy + an even-pace tick, the amber tick switches
    /// to the same even-pace line). Persisted across relaunch; defaults to `false` (every row unchanged).
    var alwaysShowPacing: Bool {
        didSet {
            defaults.set(alwaysShowPacing, forKey: Self.alwaysShowPacingKey)
            resolvedDataCache.removeAll(keepingCapacity: true)
        }
    }

    private func invalidateResolvedDataCache() {
        lineLookupByProvider.removeAll(keepingCapacity: true)
        resolvedDataCache.removeAll(keepingCapacity: true)
    }

    init(
        registry: WidgetRegistry,
        providers: [ProviderRuntime],
        cache: ProviderSnapshotCache = ProviderSnapshotCache(),
        defaults: UserDefaults = .standard,
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true },
        orderedDescriptors: (@MainActor () -> [WidgetDescriptor])? = nil,
        now: @escaping () -> Date = Date.init,
        monotonicNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        interactivePreparationTimeout: TimeInterval = WidgetDataStore.defaultInteractivePreparationTimeout,
        notificationSettings: (@MainActor () -> NotificationSettingsStore)? = nil,
        postNotification: (@MainActor (String, String, String, String) async -> Bool)? = nil,
        providerIdentityKeys: [String: String] = [:],
        providersRejectingAccountStampedCache: Set<String> = [],
        resolveDisplayName: (@MainActor (String) -> String?)? = nil,
        preloadedSnapshots: [String: ProviderSnapshot]? = nil
    ) {
        precondition(interactivePreparationTimeout > 0)
        self.interactivePreparationTimeout = interactivePreparationTimeout
        self.registry = registry
        self.providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        self.cache = cache
        self.defaults = defaults
        self.isProviderEnabled = isProviderEnabled
        self.orderedDescriptors = orderedDescriptors ?? { registry.descriptors }
        self.now = now
        self.monotonicNow = monotonicNow
        self.notificationSettings = notificationSettings
        self.postNotification = postNotification
            ?? { idPrefix, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: idPrefix, title: title, subtitle: subtitle, body: body)
            }
        self.providerIdentityKeys = providerIdentityKeys
        self.providersRejectingAccountStampedCache = providersRejectingAccountStampedCache
        self.resolveDisplayName = resolveDisplayName
        self.meterStyle = defaults.enumValue(forKey: Self.meterStyleKey, default: .remaining)
        self.resetDisplayMode = defaults.enumValue(forKey: Self.resetDisplayModeKey, default: .relative)
        self.alwaysShowPacing = defaults.bool(forKey: Self.alwaysShowPacingKey)
        // Load cached snapshots (including expired) for immediate paint, discarding entries whose
        // account stamp conflicts with the card's current identity.
        let loaded: [String: ProviderSnapshot]
        if let preloadedSnapshots {
            loaded = preloadedSnapshots
        } else {
            loaded = cache.loadSnapshots(providerIDs: registry.providers.map(\.id))
                .filter { cardID, _ in
                    guard cache.hasStaleAccountStamp(
                        providerID: cardID,
                        currentIdentityKey: providerIdentityKeys[cardID],
                        rejectsAccountStampedCache: providersRejectingAccountStampedCache.contains(cardID)
                    ) else {
                        return true
                    }
                    AppLog.info(.cache, "stale account cache discarded for \(cardID)")
                    return false
                }
        }
        self.localSnapshots = loaded
        self.snapshots = loaded
        // Only seed provider fallback state when the cached stamp matches the card's verified identity.
        for (cardID, snapshot) in loaded {
            guard let identityKey = providerIdentityKeys[cardID],
                  cache.producedByIdentityKey(providerID: cardID) == identityKey
            else { continue }
            providersByID[cardID]?.adoptLaunchSnapshot(snapshot, producedByIdentityKey: identityKey)
        }
    }

    /// Reloads the shared `ProviderSnapshotCache` mirror from disk so a long-lived `--watch`
    /// session sees snapshots written by the menu-bar app without reverting them on write.
    func reloadCacheFromDisk() {
        cache.reloadFromDisk()
    }

    /// Synchronizes snapshots imported from the shared cache into canonical local state so later
    /// rebuilds (e.g. after a partial refresh) preserve peer-written snapshots instead of reverting.
    func adoptPersistedSnapshots(_ persisted: [String: ProviderSnapshot]) {
        localSnapshots = persisted
        rebuildRenderedSnapshots()
    }

    /// Refreshes all enabled providers concurrently while staying MainActor-isolated.
    /// `force` bypasses the snapshot cache; `interactive` marks a user-attended GUI action, the only
    /// context permitted to raise a Keychain approval prompt (kept separate from `force` so CLI and
    /// background retries never trigger credential UI).
    func refreshAll(
        force: Bool = false,
        interactive: Bool = false,
        onProviderFinished: (@MainActor (String, RefreshOutcome) -> Void)? = nil
    ) async {
        let providerIDs = registry.providers.map(\.id).filter { isProviderEnabled($0) }
        if interactive {
            await prepareInteractiveRefreshIfNeeded(enabledProviderIDs: Set(providerIDs))
        }
        // `Task {}` from MainActor context inherits the isolation (a task-group child can't capture
        // the non-Sendable store), so: fire one task per provider, then await them all.
        let start = monotonicNow()
        AppLog.info(.refresh, "batch start (\(providerIDs.count) providers, force=\(force))")
        // Coalesce per-provider completion work: with N providers finishing in one pass, rebuilding
        // the rendered union and re-encoding the snapshot blob once per provider is O(N²) — defer
        // both to a single batch-end rebuild + persist.
        snapshotRebuildDeferrals += 1
        // Pre-claim eligible providers into `refreshingProviderIDs` in one `@Observable` mutation
        // instead of triggering N separate UI invalidations as each provider task starts.
        let preclaimed = Set(providerIDs.filter { shouldStartRefresh(providerID: $0, force: force) })
        if !preclaimed.isEmpty {
            refreshingProviderIDs.formUnion(preclaimed)
        }
        let tasks = providerIDs.map { providerID in
            Task {
                let outcome = await self.refresh(
                    providerID: providerID,
                    force: force,
                    interactive: interactive,
                    notifyStateChange: false,
                    preclaimed: preclaimed.contains(providerID)
                )
                onProviderFinished?(providerID, outcome)
                return outcome
            }
        }
        var outcomes: [RefreshOutcome] = []
        outcomes.reserveCapacity(tasks.count)
        for task in tasks {
            outcomes.append(await task.value)
        }
        snapshotRebuildDeferrals -= 1
        if snapshotRebuildDeferrals == 0 {
            coalescedRebuildTask?.cancel()
            coalescedRebuildTask = nil
            if pendingSnapshotRebuild {
                pendingSnapshotRebuild = false
                rebuildRenderedSnapshots()
            }
            await cache.persistPendingOffMain()
        }
        // Stamp the end of the pass so the footer countdown targets the next scheduled refresh
        // (this time + one refresh interval), mirroring the periodic loop that sleeps one interval
        // after each pass.
        lastRefreshAt = Date()
        let durationMs = durationMilliseconds(since: start)
        // Count this batch's outcomes rather than cumulative `providerErrors`.
        let refreshed = outcomes.count { $0 == .refreshed }
        let failed = outcomes.count { $0 == .failed }
        let cached = outcomes.count { $0 == .cacheHit }
        let backedOff = outcomes.count { $0 == .backedOff }
        // Failures publish too: the synced snapshot's error map must not stay frozen on a Mac whose
        // every provider is failing. Cached/backed-off outcomes changed nothing, so they don't.
        if refreshed > 0 || failed > 0 { onLocalStateChanged?() }
        AppLog.info(.refresh, "batch end (\(durationMs)ms, \(refreshed) ok / \(failed) failed / \(cached) cached / \(backedOff) backed off)")
    }

    /// Installs a prompt-capable preparation for the listed provider cards. The operation returns its
    /// actual task so the store can cancel it at the deadline; `nil` means there is nothing to prepare.
    func configureInteractiveRefreshPreparation(
        for providerIDs: Set<String>,
        makeTask: @escaping @MainActor () -> Task<Bool, Never>?
    ) {
        interactiveRefreshPreparationProviderIDs = providerIDs
        makeInteractiveRefreshPreparationTask = makeTask
    }

    private func prepareInteractiveRefreshIfNeeded(enabledProviderIDs: Set<String>) async {
        guard !interactiveRefreshPrepared,
              !interactiveRefreshPreparationProviderIDs.isDisjoint(with: enabledProviderIDs),
              let makeTask = makeInteractiveRefreshPreparationTask
        else {
            return
        }

        // Every caller joins the same bounded flight. This matters even though the footer disables its
        // button: keyboard commands and programmatic refreshes can still overlap while an approval
        // dialog is open.
        if let flight = interactivePreparationFlight {
            if await flight.value { interactiveRefreshPrepared = true }
            return
        }
        // A deadline cannot force a synchronous Security.framework call to unwind. Keep the overlap
        // valve closed until that sacrificial task really exits, but let provider refreshes proceed.
        guard !interactivePreparationStragglerActive else {
            AppLog.warn(.keychain, "hidden-account preparation is still exiting after its deadline; skipping duplicate read")
            return
        }

        interactivePreparationGeneration += 1
        let generation = interactivePreparationGeneration
        let flight = Task { [interactivePreparationTimeout] in
            await self.runInteractivePreparation(makeTask: makeTask, timeout: interactivePreparationTimeout)
        }
        interactivePreparationFlight = flight
        let succeeded = await flight.value
        if generation == interactivePreparationGeneration {
            interactivePreparationFlight = nil
        }
        if succeeded { interactiveRefreshPrepared = true }
    }

    /// A true deadline race: the watchdog resumes Refresh All without awaiting a wedged reader. The
    /// losing work task remains tracked as a straggler, preventing another prompt/read until it exits.
    private func runInteractivePreparation(
        makeTask: @MainActor () -> Task<Bool, Never>?,
        timeout: TimeInterval
    ) async -> Bool {
        guard let work = makeTask() else { return true }
        isPreparingInteractiveRefresh = true
        defer { isPreparingInteractiveRefresh = false }

        return await withCheckedContinuation { continuation in
            final class RaceState {
                var resumed = false
                var watchdog: Task<Void, Never>?
            }
            let state = RaceState()
            Task {
                let succeeded = await work.value
                guard !state.resumed else {
                    self.interactivePreparationStragglerActive = false
                    // The binding writes its durable identity before returning. If it completed after
                    // the UI deadline, remember that success instead of prompting again next click.
                    if succeeded { self.interactiveRefreshPrepared = true }
                    return
                }
                state.resumed = true
                state.watchdog?.cancel()
                continuation.resume(returning: succeeded)
            }
            state.watchdog = Task { [timeout] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !state.resumed, !Task.isCancelled else { return }
                state.resumed = true
                self.interactivePreparationStragglerActive = true
                work.cancel()
                AppLog.warn(.keychain, "hidden-account preparation timed out after \(Int(timeout))s; provider refresh will continue")
                continuation.resume(returning: false)
            }
        }
    }

    /// Reset-credit reminders cover enabled providers even when the row is hidden in Customize.
    /// Read only local snapshots; peer history and sample values cannot create expiry reminders.
    func resetExpiryNotificationMetrics() -> [ResetExpiryNotificationEvaluator.Metric] {
        registry.descriptors.compactMap { descriptor in
            guard descriptor.sample.showsResetExpiries,
                  isProviderEnabled(descriptor.providerID),
                  !loginRequired(for: descriptor.providerID),
                  let snapshot = localSnapshots[descriptor.providerID],
                  let line = snapshot.line(label: descriptor.metricLabel),
                  case .values(_, let values, _, let expiries, _, _) = line
            else { return nil }
            let identity = providerIdentityKeys[descriptor.providerID] ?? descriptor.providerID
            return ResetExpiryNotificationEvaluator.Metric(
                key: "\(descriptor.id):\(identity)",
                providerName: resolveDisplayName?(descriptor.providerID)
                    ?? providersByID[descriptor.providerID]?.provider.displayName ?? descriptor.providerID,
                expiries: values.contains(where: { $0.number > 0 }) ? expiries : [],
                canNotify: providersRefreshedThisLaunch.contains(descriptor.providerID)
            )
        }
    }

    /// Evaluates visible enabled metrics for quota pace milestones and posts newly crossed ones.
    /// Runs after each refresh pass to catch time-based pace changes; prunes state for metrics no
    /// longer in the layout so re-adding them starts fresh.
    func evaluateNotifications(now: Date = Date()) async {
        guard let settingsProvider = notificationSettings else { return }
        let toggles = settingsProvider().toggles
        // When all triggers are off, prune removed keys without resolving data; keep existing
        // evaluator state intact so an unconsumed worsening can still fire when re-enabled.
        guard toggles.anyEnabled else {
            let presentKeys = Set(
                orderedDescriptors()
                    .filter { isProviderEnabled($0.providerID) }
                    .map { "\($0.providerID).\($0.id)" }
            )
            notificationEvaluator.prune(keeping: presentKeys)
            return
        }
        // Snapshot bounded metrics upfront before awaiting deliveries so mid-pass refreshes do not
        // alter later metrics within the same pass.
        let metrics = orderedDescriptors()
            .filter { isProviderEnabled($0.providerID) }
            .compactMap { descriptor -> QuotaNotificationEvaluator.Metric? in
                let data = data(for: descriptor)
                guard data.isBounded else { return nil }
                return QuotaNotificationEvaluator.Metric(
                    key: "\(descriptor.providerID).\(descriptor.id)",
                    providerID: descriptor.providerID,
                    data: data
                )
            }
        await notificationEvaluator.evaluate(
            metrics: metrics,
            toggles: toggles,
            now: now,
            providerName: { [providersByID, resolveDisplayName] id in
                resolveDisplayName?(id) ?? providersByID[id]?.provider.displayName ?? id
            },
            post: postNotification
        )
    }

    /// Outcome of a single provider refresh pass (`.backedOff` is distinct from `.skipped` so
    /// backoff suppression is visible in logs).
    enum RefreshOutcome: Sendable { case refreshed, failed, cacheHit, skipped, backedOff }

    /// Synchronous pre-flight matching `refresh(providerID:...)` guards so `refreshAll` can batch
    /// initial `refreshingProviderIDs` insertions without flickering spinners on cached/backed-off cards.
    private func shouldStartRefresh(providerID: String, force: Bool) -> Bool {
        guard isProviderEnabled(providerID), providersByID[providerID] != nil else { return false }
        let staleAccountStamp = cache.hasStaleAccountStamp(
            providerID: providerID,
            currentIdentityKey: providerIdentityKeys[providerID],
            rejectsAccountStampedCache: providersRejectingAccountStampedCache.contains(providerID)
        )
        if !force, !staleAccountStamp, providerErrors[providerID] == nil, cachedFreshSnapshot(for: providerID) != nil {
            return false
        }
        if !force, let retryAfter = failureRetryAfter[providerID], now() < retryAfter {
            return false
        }
        return !refreshingProviderIDs.contains(providerID) && !hungRefreshProviderIDs.contains(providerID)
    }

    private func cachedFreshSnapshot(for providerID: String) -> ProviderSnapshot? {
        let descriptors = registry.limitDescriptorsByProvider[providerID] ?? []
        let currentNow = now()
        return cache.snapshot(providerID: providerID) { snapshot, referenceDate, defaultTTL in
            ExhaustedPollingPolicy.effectiveTTL(
                for: snapshot,
                referenceDate: referenceDate,
                descriptors: descriptors,
                defaultTTL: defaultTTL,
                now: currentNow
            )
        }
    }

    @discardableResult
    func refresh(
        providerID: String,
        force: Bool = false,
        interactive: Bool = false,
        notifyStateChange: Bool = true
    ) async -> RefreshOutcome {
        await refresh(
            providerID: providerID,
            force: force,
            interactive: interactive,
            notifyStateChange: notifyStateChange,
            preclaimed: false
        )
    }

    private func refresh(
        providerID: String,
        force: Bool,
        interactive: Bool,
        notifyStateChange: Bool,
        preclaimed: Bool
    ) async -> RefreshOutcome {
        var ownsRefreshSlot = preclaimed
        defer {
            if ownsRefreshSlot {
                refreshingProviderIDs.remove(providerID)
            }
        }
        guard isProviderEnabled(providerID) else { return .skipped }
        // A TTL-fresh entry that provably belongs to another account (swap since it was written) must
        // not short-circuit the refresh — under persisted freshness (the one-shot CLI) it would copy
        // the previous account's snapshot back in. Treat it as a miss so the fetch overwrites it.
        let staleAccountStamp = cache.hasStaleAccountStamp(
            providerID: providerID,
            currentIdentityKey: providerIdentityKeys[providerID],
            rejectsAccountStampedCache: providersRejectingAccountStampedCache.contains(providerID)
        )
        if !force, !staleAccountStamp, providerErrors[providerID] == nil, let cached = cachedFreshSnapshot(for: providerID) {
            // Skip the no-op write: `@Observable` doesn't compare values, so unconditionally
            // re-assigning an unchanged snapshot would re-render the menu-bar label every pass.
            AppLog.debug(.refresh, "cache hit \(providerID)")
            if localSnapshots[providerID] != cached {
                localSnapshots[providerID] = cached
                requestSnapshotRebuild()
            }
            return .cacheHit
        }
        if !force { AppLog.debug(.refresh, "cache miss \(providerID)") }

        // A provider that just failed isn't cached, so nothing else stops the loop from re-probing it on
        // every wake. Hold off until its backoff expires; the manual `force` refresh ignores the backoff.
        if !force, let retryAfter = failureRetryAfter[providerID], now() < retryAfter {
            AppLog.debug(.refresh, "backoff skip \(providerID) (failed <\(Int(Self.failureRetryBackoff))s ago)")
            return .backedOff
        }

        guard let provider = providersByID[providerID] else { return .skipped }
        // Skip if an in-flight refresh already owns this provider (e.g. the background timer racing the
        // first popover open), so we never fire duplicate network calls for the same provider.
        if !ownsRefreshSlot {
            guard !refreshingProviderIDs.contains(providerID) else {
                AppLog.debug(.refresh, "cache skip \(providerID) (already in flight)")
                return .skipped
            }
        }
        // A timed-out attempt's straggler may still be running detached; don't stack a second
        // network/auth pass on the same runtime while it lives (see `hungRefreshProviderIDs`).
        guard !hungRefreshProviderIDs.contains(providerID) else {
            AppLog.debug(.refresh, "hung-refresh skip \(providerID) (straggler still running)")
            return .skipped
        }
        if !ownsRefreshSlot {
            refreshingProviderIDs.insert(providerID)
            ownsRefreshSlot = true
        }
        let start = monotonicNow()
        // Each provider owns its ceiling (`ProviderRuntime.refreshTimeout`).
        let refreshTimeout = provider.refreshTimeout
        // Race the refresh against a watchdog without awaiting a non-cancellable straggler; the
        // loser is discarded via `resumed` and tracked in `hungRefreshProviderIDs` until it exits.
        let timedOutSnapshot: ProviderSnapshot? = await withCheckedContinuation { continuation in
            final class RaceState { var resumed = false; var watchdog: Task<Void, Never>? }
            let state = RaceState()
            let refreshTask = Task { [force, interactive] in
                let snapshot = await ProviderRefreshContext.$isForced.withValue(force) {
                    await ProviderRefreshContext.$isManual.withValue(interactive) {
                        await provider.refresh()
                    }
                }
                guard !state.resumed else {
                    // Lost the race: this straggler just exited, so the runtime is idle again —
                    // lift the overlap guard.
                    self.hungRefreshProviderIDs.remove(providerID)
                    return
                }
                state.resumed = true
                state.watchdog?.cancel()
                continuation.resume(returning: snapshot)
            }
            state.watchdog = Task { [refreshTimeout] in
                try? await Task.sleep(for: .seconds(refreshTimeout))
                guard !state.resumed, !Task.isCancelled else { return }
                state.resumed = true
                refreshTask.cancel()
                // The provider's work may still be running detached (cancellation is cooperative,
                // and e.g. Kimi's token refresh awaits a detached task that ignores it). The outer
                // `defer` is about to release `refreshingProviderIDs`, so hold a separate overlap
                // guard until the straggler exits — overlapping auth/network attempts on one
                // runtime is worse than waiting.
                self.hungRefreshProviderIDs.insert(providerID)
                continuation.resume(returning: nil)
            }
        }
        // Timed out: the deadline won the race. Surface it like any failed refresh — error card +
        // backoff — and keep the last-good snapshot on screen.
        guard var snapshot = timedOutSnapshot else {
            let message = "Refresh timed out after \(Int(refreshTimeout))s"
            providerErrors[providerID] = message
            providerConnectPrompts.remove(providerID)
            failureRetryAfter[providerID] = now().addingTimeInterval(Self.failureRetryBackoff)
            AppLog.warn(.refresh, "\(providerID) timed out after \(Int(refreshTimeout * 1000))ms; keeping last-good snapshot")
            if notifyStateChange { onLocalStateChanged?() }
            return .failed
        }
        // A canceled refresh may still return if a provider's underlying work is non-throwing. Never
        // publish that potentially partial snapshot; keep the last-good state exactly as it was.
        guard !Task.isCancelled else {
            AppLog.debug(.refresh, "cancelled \(providerID) refresh; keeping last-good snapshot")
            return .skipped
        }
        let durationMs = durationMilliseconds(since: start)
        if TimeInterval(durationMs) >= Self.slowProviderRefreshThreshold * 1000 {
            AppLog.warn(
                .refresh,
                "\(providerID) slow refresh (\(durationMs)ms, threshold=\(Int(Self.slowProviderRefreshThreshold * 1000))ms)"
            )
        }
        if let message = Self.errorMessage(in: snapshot) {
            // Failed refresh: surface the error but keep the last good snapshot on screen rather than
            // collapsing every row to "No data". The provider error string is already user-safe.
            providerErrors[providerID] = message
            if snapshot.loginRequired == true { providerLoginFailures.insert(providerID) }
            // A connect prompt travels this same path but renders neutrally — remember which it is.
            if snapshot.lines.first?.isConnectPrompt == true {
                providerConnectPrompts.insert(providerID)
            } else {
                providerConnectPrompts.remove(providerID)
            }
            // Negative-cache the failure so a wake burst can't re-probe this provider in a tight loop.
            failureRetryAfter[providerID] = now().addingTimeInterval(Self.failureRetryBackoff)
            AppLog.warn(.refresh, "\(providerID) failed: \(message)")
            if notifyStateChange { onLocalStateChanged?() }
            return .failed
        }
        if providerErrors[providerID] != nil {
            providerErrors[providerID] = nil
        }
        providerConnectPrompts.remove(providerID)
        switch snapshot.loginRequired {
        case true?: providerLoginFailures.insert(providerID)
        case false?: providerLoginFailures.remove(providerID)
        case nil:
            if snapshots[providerID]?.loginRequired == true { providerLoginFailures.insert(providerID) }
        }
        // Recovered: drop any backoff so the provider resumes the normal cadence immediately.
        failureRetryAfter[providerID] = nil
        // A provider can refresh its live limits successfully while its optional local log/CSV scan
        // produces no result. Keep only the last-good normalized history in that case; the new plan,
        // limits, warnings, and timestamp still win. A non-nil empty history remains authoritative and
        // clears the old rows, because it proves the scan completed and found no usage.
        if snapshot.usageHistory == nil,
           let history = localSnapshots[providerID]?.usageHistory,
           let descriptor = registry.historyDescriptorsByProvider[providerID]
        {
            snapshot.usageHistory = history
            snapshot = UsageHistorySnapshotRenderer.render(
                local: snapshot,
                history: history,
                descriptor: descriptor,
                now: now(),
                combined: false
            )
            AppLog.debug(.refresh, "preserved last-good history for \(providerID) after scan miss")
        }
        localSnapshots[providerID] = snapshot
        // A wait-notice snapshot shows values the provider could not revalidate (Claude's limits
        // kept through a rate limit), so it does not unlock new reset-credit reminders.
        if snapshot.resolvedWarningAction != .wait {
            providersRefreshedThisLaunch.insert(providerID)
        }
        // Stamp with the producing account identity when resolved; for `.wait` notices (e.g., rate
        // limits carrying older fetch timestamps), count freshness from this check via `checkedAt`.
        let launchIdentityKey = providerIdentityKeys[providerID]
        cache.store(
            snapshot,
            producedByIdentityKey: launchIdentityKey == nil
                ? nil
                : provider.snapshotAccountIdentityKey ?? launchIdentityKey,
            checkedAt: snapshot.resolvedWarningAction == .wait ? now() : nil,
            persist: snapshotRebuildDeferrals == 0
        )
        requestSnapshotRebuild()
        if notifyStateChange { onLocalStateChanged?() }
        AppLog.info(.refresh, "\(providerID) ok (\(durationMs)ms)")
        return .refreshed
    }

    private func durationMilliseconds(since start: TimeInterval) -> Int {
        max(0, Int((monotonicNow() - start) * 1000))
    }

    /// Clears a provider's failure backoff so the next pass probes it immediately. Called when the user
    /// re-enables a provider: the enablement wake exists to fetch promptly, so a stale backoff from a
    /// failure just before it was turned off must not suppress that fetch (the loop wouldn't otherwise
    /// retry until the 5-minute heartbeat). The periodic loop never calls this — only the user action does.
    func clearFailureBackoff(for providerID: String) {
        failureRetryAfter[providerID] = nil
    }

    /// Rebuild the in-memory union immediately after a provider toggle. Local cached data remains
    /// available to direct API reads, but disabled providers stop receiving peer contributions.
    func providerEnablementDidChange() {
        rebuildRenderedSnapshots()
    }

    /// Replaces the downloaded peer set. A duplicate device document resolves to the newest valid
    /// one, and this Mac's own downloaded copy is excluded in favor of current memory.
    func setPeerHistoryDocuments(_ documents: [UsageHistoryDocument], ownDeviceID: String) {
        let nextPeers = UsageHistoryDocument.newestByDevice(documents)
            .filter { $0.deviceID != ownDeviceID }
        guard nextPeers != peerHistoryDocuments else { return }
        peerHistoryDocuments = nextPeers
        rebuildRenderedSnapshots()
    }

    func clearPeerHistoryDocuments() {
        guard !peerHistoryDocuments.isEmpty else { return }
        peerHistoryDocuments = []
        rebuildRenderedSnapshots()
    }

    func localHistoryDocument(deviceID: String, deviceName: String, updatedAt: Date = Date()) -> UsageHistoryDocument {
        var providers: [String: ProviderUsageHistory] = [:]
        var identities: [String: String] = [:]
        // Every machine-local card syncs — account cards included. Their ids are identity-derived,
        // so they mean the same account on every Mac; the identities map additionally lets peers
        // match a default card's history to whatever card that account is over there (see
        // `PeerHistoryRemapper`).
        for (providerID, descriptor) in registry.historyDescriptorsByProvider
        where descriptor.scope == .machineLocal && isProviderEnabled(providerID) {
            if let history = localSnapshots[providerID]?.usageHistory {
                providers[providerID] = history
                if let identity = providerIdentityKeys[providerID] {
                    identities[providerID] = identity
                }
            }
        }
        return UsageHistoryDocument(
            deviceID: deviceID,
            deviceName: deviceName,
            updatedAt: updatedAt,
            providers: providers,
            identities: identities.isEmpty ? nil : identities
        )
    }

    /// The companion payload to `localHistoryDocument`: this Mac's rendered live state for every
    /// enabled provider, written for the iOS app. Built from `localSnapshots` only — peer
    /// contributions never republish — and unlike history it includes account-wide providers such
    /// as Cursor, because a live snapshot is per-device display state, not additive history.
    func localSnapshotDocument(deviceID: String, deviceName: String, updatedAt: Date = Date()) -> DeviceSnapshotDocument {
        var snapshots = localSnapshots.filter { isProviderEnabled($0.key) }
        for (id, var snapshot) in snapshots {
            // Strip the raw daily series: the rendered lines already carry every display value, and
            // the machine-local series ships in the record's history payload. Not duplicating it
            // keeps the per-device record far from CloudKit's 1 MB record limit.
            snapshot.usageHistory = nil
            // The publish boundary is a display boundary, like the CLI/API: renames live only in
            // the account registry (never baked into cached snapshots), so resolve them here or
            // companion apps would show the derived name instead of the user's chosen one.
            if let resolved = resolveDisplayName?(id) {
                snapshot.displayName = resolved
            }
            snapshots[id] = snapshot
        }
        let errors = providerErrors.filter { isProviderEnabled($0.key) }
        // Error-only providers (no last-good snapshot) carry no display name anywhere else in the
        // record, so resolve theirs here — same boundary rule as the card titles above.
        var names: [String: String] = [:]
        for id in errors.keys where snapshots[id] == nil {
            names[id] = resolveDisplayName?(id) ?? registry.provider(id: id)?.displayName ?? id
        }
        // The connect-prompt flavor travels with the errors it describes, so a companion app can
        // render those entries neutrally instead of as warnings.
        let connectPrompts = providerConnectPrompts.filter { errors.keys.contains($0) }
        return DeviceSnapshotDocument(
            deviceID: deviceID,
            deviceName: deviceName,
            updatedAt: updatedAt,
            snapshots: snapshots,
            providerErrors: errors,
            providerNames: names.isEmpty ? nil : names,
            providerConnectPrompts: connectPrompts.isEmpty ? nil : connectPrompts
        )
    }

    /// Rebuild now, unless a batch pass is in flight — then via a short debounce so a burst of
    /// provider completions costs one rebuild while a fast provider still publishes promptly
    /// instead of waiting out the batch's slowest card. Only the refresh paths route through this;
    /// user-driven changes (enablement, peer documents) rebuild immediately.
    private func requestSnapshotRebuild() {
        guard snapshotRebuildDeferrals > 0 else {
            rebuildRenderedSnapshots()
            return
        }
        pendingSnapshotRebuild = true
        guard coalescedRebuildTask == nil else { return }
        coalescedRebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.coalescedRebuildTask = nil
            // Mid-batch publish updates the UI only; disk persistence runs once off-main at batch
            // end (or synchronously in `flushPendingSnapshotWork` on app termination).
            if self.pendingSnapshotRebuild {
                self.pendingSnapshotRebuild = false
                self.rebuildRenderedSnapshots()
            }
        }
    }

    /// Synchronously publish pending UI state and flush deferred snapshot writes to disk. Called on
    /// app termination so a quit mid-batch does not drop completed providers' snapshots. (Mid-batch
    /// debounces update the UI only, and batch completion encodes off-main via `persistPendingOffMain`.)
    func flushPendingSnapshotWork() {
        if pendingSnapshotRebuild {
            pendingSnapshotRebuild = false
            rebuildRenderedSnapshots()
        }
        cache.persistPending()
    }

    private func rebuildRenderedSnapshots() {
        guard !peerHistoryDocuments.isEmpty else {
            snapshots = localSnapshots
            remoteOnlySpend = []
            return
        }
        let renderDate = now()
        let enabledDescriptors = registry.historyDescriptorsByProvider.reduce(
            into: [String: UsageHistoryDescriptor]()
        ) { result, entry in
            if isProviderEnabled(entry.key) { result[entry.key] = entry.value }
        }
        // Match peers by account identity, not card id — the same account can be the default card
        // on one Mac and an extra account card on another. Whatever matches no local card at all
        // becomes a Total Spend-only remote entry below.
        let remapped = PeerHistoryRemapper.remap(
            documents: peerHistoryDocuments,
            localCardIDs: Set(registry.providers.map(\.id)),
            localIdentityByCardID: providerIdentityKeys
        )
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: localSnapshots,
            peerHistories: remapped.histories,
            descriptors: enabledDescriptors,
            now: renderDate
        )
        remoteOnlySpend = Self.renderRemoteOnlySpend(
            remapped.remoteOnly,
            registry: registry,
            enabledDescriptors: enabledDescriptors,
            now: renderDate
        )
        var rendered = localSnapshots
        for (providerID, history) in merged {
            guard let descriptor = registry.historyDescriptorsByProvider[providerID],
                  let provider = registry.provider(id: providerID)
            else { continue }
            let local = localSnapshots[providerID] ?? ProviderSnapshot(
                providerID: providerID,
                displayName: provider.displayName,
                lines: [],
                refreshedAt: peerHistoryDocuments.map(\.updatedAt).max() ?? renderDate
            )
            rendered[providerID] = UsageHistorySnapshotRenderer.render(
                local: local,
                history: history,
                descriptor: descriptor,
                now: renderDate
            )
        }
        snapshots = rendered
    }

    /// Synthesize Total Spend entries for accounts that exist only on other Macs: a pseudo provider
    /// (family icon, "Claude · Mac mini" name) plus a snapshot carrying the standard spend-tile
    /// lines, rendered from the merged remote history by the same renderer real cards use.
    private static func renderRemoteOnlySpend(
        _ remoteOnly: [PeerHistoryRemapper.RemoteOnlyHistory],
        registry: WidgetRegistry,
        enabledDescriptors: [String: UsageHistoryDescriptor],
        now: Date
    ) -> [(provider: Provider, snapshot: ProviderSnapshot)] {
        remoteOnly.compactMap { entry in
            // Any enabled sibling in the family provides the icon and history metadata when no bare
            // default-home card exists; if the whole family is disabled, exclude remote spend too.
            guard let familyProvider = registry.providers.first(where: {
                let isFamily = ProviderAccountID.family(of: $0.id) == entry.family
                return isFamily && enabledDescriptors[$0.id] != nil
            }),
                  let descriptor = enabledDescriptors[familyProvider.id]
            else { return nil }
            let history = UsageHistoryAggregator.mergeHistories(entry.histories, now: now)
            guard !history.series.daily.isEmpty else { return nil }

            // Use a distinct `@peer-` provider ID to avoid colliding with real local cards while
            // naming the slice by its identity-derived card ID.
            let provider = Provider(
                id: "\(entry.family)@peer-\(ProviderAccountID.hash8(entry.identityKey))",
                displayName: entry.cardID,
                icon: familyProvider.icon
            )
            let empty = ProviderSnapshot(
                providerID: provider.id,
                displayName: provider.displayName,
                lines: [],
                refreshedAt: now
            )
            let snapshot = UsageHistorySnapshotRenderer.render(
                local: empty,
                history: history,
                descriptor: descriptor,
                now: now
            )
            return (provider, snapshot)
        }
    }

    func loginRequired(for providerID: String) -> Bool {
        // A transport failure cannot prove that an earlier login failure has recovered. Keep
        // that state until a successful snapshot replaces it, including partial-success warnings.
        return providerLoginFailures.contains(providerID)
            || snapshots[providerID]?.loginRequired == true
            || noticeIsConnectPrompt(for: providerID)
    }

    /// The provider's latest refresh error, or `nil` when its last refresh succeeded.
    func errorMessage(for providerID: String) -> String? {
        providerErrors[providerID]
    }

    /// Returns a compact notice replacing unavailable metrics when placed rows are empty or missing
    /// bounded bars (respecting `warningReplacesEmptyRows` when there is no hard error).
    func usageUnavailableMessage(for providerID: String, placedDescriptors: [WidgetDescriptor]) -> String? {
        guard let message = headerNotice(for: providerID) else { return nil }
        if errorMessage(for: providerID) == nil,
           snapshots[providerID]?.warningReplacesEmptyRows == false {
            return nil
        }
        let rows = placedDescriptors.filter { $0.providerID == providerID }.map { data(for: $0) }
        let hasEmptyBars = rows.contains { $0.isBounded && !$0.hasData }
        return hasEmptyBars || !rows.contains(where: \.hasData) ? message : nil
    }

    /// Soft warning from the latest successful snapshot; prefer `headerNotice(for:)` in UI so a
    /// current hard error takes precedence.
    func warningMessage(for providerID: String) -> String? {
        snapshots[providerID]?.warning
    }

    /// Header notice with hard refresh errors taking precedence over a cached snapshot warning.
    func headerNotice(for providerID: String) -> String? {
        errorMessage(for: providerID) ?? warningMessage(for: providerID)
    }

    /// Action for `headerNotice(for:)`: hard errors always allow manual `.refresh`, while soft
    /// warnings follow `resolvedWarningAction` (e.g., `.wait` for rate limits).
    func headerNoticeAction(for providerID: String) -> ProviderSnapshot.WarningAction {
        if errorMessage(for: providerID) != nil { return .refresh }
        return snapshots[providerID]?.resolvedWarningAction ?? .refresh
    }

    /// Whether the active `headerNotice(for:)` is a neutral connect prompt rather than an error.
    func noticeIsConnectPrompt(for providerID: String) -> Bool {
        if errorMessage(for: providerID) != nil {
            return providerConnectPrompts.contains(providerID)
        }
        return snapshots[providerID]?.warningIsConnectPrompt ?? false
    }

    /// A snapshot that carries only error lines is a failed refresh; its message comes from the badge.
    private static func errorMessage(in snapshot: ProviderSnapshot) -> String? {
        guard snapshot.lines.allSatisfy(\.isError),
              case .badge(_, let text, _, _) = snapshot.lines.first
        else { return nil }
        return text
    }

    func data(for descriptor: WidgetDescriptor) -> WidgetData {
        // Read tracked `@Observable` properties unconditionally so SwiftUI callers subscribe to
        // updates even on cache hits.
        let snapshot = snapshots[descriptor.providerID]
        let currentMeterStyle = meterStyle
        let currentResetDisplayMode = resetDisplayMode
        let currentAlwaysShowPacing = alwaysShowPacing

        if let cached = resolvedDataCache[descriptor.id] {
            return cached
        }

        var result: WidgetData
        if let snapshot,
           let line = cachedLine(label: descriptor.metricLabel, in: snapshot, providerID: descriptor.providerID),
           let data = resolve(line, descriptor: descriptor) {
            result = data
            if let title = snapshot.lineTitles?[descriptor.metricLabel] {
                result.title = title
            }
        } else {
            // No real metric line backs this placed tile, so the sample's numbers are placeholders.
            // Flag it as no-data; the tile renders "No data" instead of inventing usage.
            result = descriptor.sample
            result.hasData = false
        }

        // Single global choke point: dashboard/share rows and menu-bar values all funnel through here,
        // so stamping the mode once makes them follow the global setting. Inert for unbounded rows
        // (limit == nil), whose displayed value ignores displayMode.
        result.displayMode = currentMeterStyle
        result.resetDisplayMode = currentResetDisplayMode
        result.alwaysShowPacing = currentAlwaysShowPacing
        resolvedDataCache[descriptor.id] = result
        return result
    }

    private func cachedLine(
        label: String,
        in snapshot: ProviderSnapshot,
        providerID: String
    ) -> MetricLine? {
        if let index = lineLookupByProvider[providerID] {
            return index[label]
        }
        var index: [String: MetricLine] = [:]
        index.reserveCapacity(snapshot.lines.count)
        for line in snapshot.lines where index[line.label] == nil {
            index[line.label] = line
        }
        lineLookupByProvider[providerID] = index
        return index[label]
    }

    /// Whether a descriptor applies to the provider's current account type (defaults to `true` when
    /// `applicableMetricIDs` is unset). Separate from `data(for:)` so applicable rows with partial
    /// responses still render their no-data state.
    func isMetricApplicable(_ descriptor: WidgetDescriptor) -> Bool {
        snapshots[descriptor.providerID]?.applicableMetricIDs?.contains(descriptor.id) ?? true
    }

    /// Plan label from the provider's latest snapshot, if any.
    func plan(for providerID: String) -> String? {
        snapshots[providerID]?.plan
    }

    /// Snapshot age threshold before showing an "Outdated" hint (two intervals avoids normal-cycle flicker).
    static let stalenessThreshold = RefreshSetting.interval * 2

    /// Returns an "Outdated" hint with exact age tooltip once the snapshot ages past its expected
    /// staleness threshold (10m normally or when failing/warned, up to 35m while an exhausted
    /// account is intentionally polling every 30m).
    func stalenessHint(for providerID: String) -> StalenessHint? {
        guard let snapshot = snapshots[providerID] else { return nil }
        let age = now().timeIntervalSince(snapshot.refreshedAt)
        let threshold = ExhaustedPollingPolicy.stalenessThreshold(
            for: snapshot,
            descriptors: registry.limitDescriptorsByProvider[providerID] ?? [],
            hasActiveError: providerErrors[providerID] != nil
        )
        guard age >= threshold, let duration = Formatters.compactDuration(age, rounding: .down) else {
            return nil
        }
        return StalenessHint(label: "Outdated", tooltip: "Last updated \(duration) ago")
    }

    private func resolve(_ line: MetricLine, descriptor: WidgetDescriptor) -> WidgetData? {
        switch line {
        case .progress(_, let used, let limit, let format, let resetsAt, let periodDurationMs, _):
            // Clamp percent meters to 0...100; leave dollar/count overages raw so spent states stay accurate.
            let normalizedUsed = format == .percent ? ProviderParse.clampPercent(used) : used
            var result = WidgetData(
                title: descriptor.sample.title,
                icon: descriptor.sample.icon,
                kind: format.metricKind,
                currencyCode: format.currencyCode,
                used: normalizedUsed,
                limit: limit,
                countSuffix: format.countSuffix,
                valuePrefix: descriptor.sample.valuePrefix,
                resetsAt: resetsAt,
                periodDurationMs: periodDurationMs,
                limitNoun: descriptor.sample.limitNoun,
                infoNote: descriptor.sample.infoNote
            )
            // Descriptor opt-in (session-window meters read "Not started" when unused); the fresh
            // `.progress` result doesn't start from the sample, so carry the signal explicitly.
            result.sessionStartSignal = descriptor.sample.sessionStartSignal
            return result
        case .text:
            // Text lines carry provider notices for the local API; no dashboard descriptor consumes
            // them. Numeric widgets use typed progress/values lines and must never parse display text.
            return nil
        case .values(_, let values, _, let expiriesAt, let unknownModels, let modelBreakdown):
            // The number is carried raw — no regex re-parse. Presentation (title, icon, selection,
            // trailing word) comes from the descriptor's sample; the live numbers come from the line.
            var data = descriptor.sample
            data.values = values
            // A `.values` line is unbounded by definition (see `MetricLine`), so it never renders as a
            // meter even when the descriptor template carries a placeholder limit — e.g. Claude's
            // `claude.extra` is `boundedDollars` for its capped `.progress` case but feeds an uncapped
            // `.values` row when there's no monthly cap.
            data.limit = nil
            // Optional expiry instants (Codex rate-limit-reset credits): surfaced in the row's hover
            // tooltip (see `expiryTooltip`), with the row re-rendering on the clock tick so they stay live.
            data.expiriesAt = expiriesAt
            // Unknown-model names (Cursor spend tiles): drive the label warning triangle whose hover lists
            // the models this period used that the pricing manifest can't price, so the cost is incomplete.
            data.unknownModels = unknownModels
            data.modelBreakdown = modelBreakdown
            // A tile whose selection finds no value (e.g. a cost-only tile on a day the scanner couldn't
            // price) has nothing real to show — render "No data" rather than a misleading $0.00 / 0.
            data.hasData = !data.selectedValues.isEmpty
            // The ⓘ is data-driven: it shows when a *shown* value is locally estimated (a spend row's
            // dollars) and stays off for a measured one (its tokens), so the tokens-only tile reads clean.
            data.infoNote = data.selectedValues.contains(where: \.estimated)
                ? WidgetData.localEstimateNote
                : descriptor.sample.infoNote
            return data
        case .badge(_, let text, _, let subtitle):
            var data = descriptor.sample
            data.valueTextOverride = text
            data.subtitleOverride = subtitle
            return data
        case .chart(_, let points, let note):
            // Presentation (title, icon) from the sample; the live per-day points from the line. No
            // points means the source was read but had no usable day — render "No data", not an empty
            // axis (and so descriptor template data never leaks onto the dashboard).
            var data = descriptor.sample
            data.isChart = true
            data.chartPoints = points
            data.chartNote = note
            data.hasData = !points.isEmpty
            return data
        }
    }

}
