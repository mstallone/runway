import Foundation
import Observation

/// Composition root: owns the (constant) registry and the (mutable) stores, injected
/// into the SwiftUI environment.
@MainActor
@Observable
final class AppContainer {
    let registry: WidgetRegistry
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    /// Default-on private CloudKit sync: one record per device carrying additive machine-local
    /// daily history plus the live snapshot companion apps read.
    let iCloudSync: ICloudUsageSyncStore
    /// Single source of truth for which providers the user has turned off. Both stores consult it (via
    /// injected closures) and the Customize provider list drives it.
    let enablement: ProviderEnablementStore
    /// Providers that need a user-supplied API key (currently OpenRouter and Z.ai), conforming to
    /// `APIKeyManaging`. Each matching Customize provider detail shows an API Key section and writes
    /// changes through the capability. Empty when no installed provider needs a user key.
    let apiKeyProviders: [any APIKeyManaging]
    /// Preferences shared by the pace and reset-credit notification evaluators and Settings.
    let notificationSettings: NotificationSettingsStore
    /// Source of truth for the popover's transparency: the persisted Increase Transparency toggle, the
    /// ephemeral secret-code easter-egg state, and the system accessibility flags it yields to. Read by both
    /// the SwiftUI surface and the AppKit panel (`StatusItemController`).
    let transparency: PopoverTransparencyStore
    /// Shared wall clock for time-relative popover text, started and stopped on panel show/hide.
    let clock = DashboardClock()
    /// Tracks display sleep, system sleep, screen lock, and fast-user-switch session activity so
    /// background polling pauses whenever the user is away from the computer.
    let userPresence = UserPresenceMonitor()
    /// The menu bar's screen-share privacy mode: the persisted Hide From Screen Share toggle
    /// plus the live capture signal. Read by `StatusItemImageUpdater` to swap the strip for the
    /// wordmark while the screen is shared or recorded.
    let privacy: MenuBarPrivacyStore
    /// One-time onboarding state (the first-run Customize hint card). Only ever marked pending by
    /// `FirstRunSeeder` on a fresh install, so existing installs never see the card.
    let onboarding: OnboardingStore
    /// Exact-card router for Codex rate-limit reset claims (the app's only provider-API write).
    /// Every service shares its own card runtime's scoped auth store and usage client.
    let codexResetClaims: CodexResetClaimRouter
    /// The account registry the launch pass reconciled. The UI observes it live: a rename
    /// (`customLabel`) re-titles the card everywhere without a relaunch.
    let accounts: ProviderAccountsStore
    /// The provider runtimes, kept so on-demand credential detection (the Customize "Reset All" reseed)
    /// can re-probe `hasLocalCredentials()` the same way first-run seeding does.
    private let providers: [ProviderRuntime]
    /// Read-only usage API on 127.0.0.1:6736 for other local apps (silently off when the port is taken).
    private let localAPI: LocalUsageServer
    // A `let` of a `Sendable` `Task` is implicitly nonisolated, so the nonisolated `deinit` can cancel it.
    private let refreshTask: Task<Void, Never>
    private let resetNotificationTask: Task<Void, Never>
    /// The fresh-install credential-detection pass (see `FirstRunSeeder`); `nil` on every later launch.
    private let seedTask: Task<Void, Never>?
    /// The new-provider credential-detection pass (see `NewProviderSeeder`); `nil` unless this launch is
    /// the first with a provider the install has never seen.
    private let newProviderTask: Task<Void, Never>?
    /// Persists a fresh `ShellEnvironmentSnapshot` once the login-shell capture completes, so the next
    /// launch can read shell-exported facts (provider home overrides) even when its own capture is slow.
    private let shellEnvironmentSnapshotTask: Task<Void, Never>
    /// `shouldSeedFirstRun` includes a resumable marker captured before `SettingsMigrator.migrate()`.
    /// See `AppDelegate`.
    init(shouldSeedFirstRun: Bool = false) async {
        // Warm the bundled/cached pricing tables off-main while launch discovery runs so the first
        // provider refresh doesn't block waiting to decode the catalogs serially.
        Task.detached(priority: .utility) {
            _ = await ModelPricingStore.shared.current()
        }
        // Capture the user's login-shell environment off-main so provider keys exported in a shell
        // profile (e.g. OPENROUTER_API_KEY) resolve in a Finder/Dock-launched build, not only when
        // run from a terminal. Account assembly needs identity-relevant home overrides on a genuine
        // first launch, so suspend the main actor until the bounded capture finishes. Later launches
        // already have pinned identity facts and can keep warming the live environment in parallel.
        if ShellEnvironmentSnapshotStore.launchSnapshot == nil {
            _ = await LoginShellEnvironment.shared.ensureCapturedAsync()
        } else {
            LoginShellEnvironment.shared.prewarm()
        }
        // Persist identity-relevant facts once capture lands so the next launch has them even if
        // its own capture is slow (see `ShellEnvironmentSnapshot`).
        self.shellEnvironmentSnapshotTask = ShellEnvironmentSnapshotStore(defaults: .standard).startRefreshTask()
        // The launch account pass: which account is signed in at each family's default home, plus
        // the config-dir scan for extra Claude logins. Feeds the snapshot cache's account stamp,
        // reconciles the account registry, and hands the catalog its extra-card build plan.
        let accounts = ProviderAccountsStore()
        let accountAssembly = await ProviderAccountAssembly.make(accountsStore: accounts, waitsForLoginShell: true)
        self.accounts = accounts
        let providers = ProviderCatalog.make(
            claudeCards: accountAssembly.claudeCards,
            claudeDefaultDisplayName: accountAssembly.claudeDefaultDisplayName,
            defaultClaudeExtraLogRoots: accountAssembly.defaultClaudeExtraLogRoots,
            codexCards: accountAssembly.codexCards,
            codexIdentityCache: accountAssembly.codexIdentityCache
        )
        let registry = WidgetRegistry.from(providers)
        let apiKeyProviders = providers.compactMap { $0 as? any APIKeyManaging }
        let enablement = ProviderEnablementStore()
        let notificationSettings = NotificationSettingsStore()
        let layout = LayoutStore(
            registry: registry,
            isProviderEnabled: { [enablement] in enablement.isEnabled($0) }
        )
        let dataStore = WidgetDataStore(
            registry: registry,
            providers: providers,
            isProviderEnabled: { [enablement] in enablement.isEnabled($0) },
            orderedDescriptors: { [layout] in layout.visiblePlaced.compactMap { layout.descriptor(for: $0) } },
            notificationSettings: { notificationSettings },
            providerIdentityKeys: accountAssembly.identityKeysByCard,
            providersRejectingAccountStampedCache: accountAssembly.cardsRejectingAccountStampedCache,
            resolveDisplayName: { [accounts] in accounts.resolvedDisplayName(cardID: $0) }
        )
        let codexProviderIDs = Set(providers.compactMap { ($0 as? CodexProvider)?.provider.id })
        dataStore.configureInteractiveRefreshPreparation(for: codexProviderIDs) {
            accountAssembly.startCodexIdentityBindingTask()
        }
        let userPresence = self.userPresence
        let iCloudSync = ICloudUsageSyncStore(dataStore: dataStore, userPresence: userPresence)
        // Re-enabling a provider should fetch it promptly, so clear any leftover failure backoff before
        // the enablement wake refreshes. `weak` breaks the cycle (dataStore already captures enablement).
        enablement.onProviderEnabled = { [weak dataStore] id in dataStore?.clearFailureBackoff(for: id) }
        enablement.onChange = { [weak dataStore, weak iCloudSync] in
            dataStore?.providerEnablementDidChange()
            iCloudSync?.scheduleWrite()
        }
        // Fresh installs start minimal: seed the enabled-provider list (Claude/Codex/Cursor right away,
        // then the detected set once the local credential probe finishes). No-op on every later launch.
        let onboarding = OnboardingStore()
        self.seedTask = FirstRunSeeder.seedIfNeeded(
            isFreshInstall: shouldSeedFirstRun,
            providers: providers,
            enablement: enablement,
            onboarding: onboarding
        )
        if shouldSeedFirstRun {
            SettingsMigrator.completeFirstRunSeed()
        }
        // Providers added by an update get the same credential detection on their first launch — enabled
        // only when the user actually has the tool. Runs every launch; a no-op unless the registry has a
        // provider this install has never seen (fresh installs were just baselined by FirstRunSeeder).
        self.newProviderTask = NewProviderSeeder.reconcileIfNeeded(
            providers: providers,
            enablement: enablement
        )
        self.providers = providers
        self.onboarding = onboarding
        self.registry = registry
        self.enablement = enablement
        self.apiKeyProviders = apiKeyProviders
        self.notificationSettings = notificationSettings
        self.layout = layout
        self.dataStore = dataStore
        self.iCloudSync = iCloudSync

        // One claim service per Codex card. Each shares that card's credential loading and HTTP client,
        // and refreshes that exact card after a successful claim. The forced refresh returns `.skipped`
        // when another refresh already owns the provider — and that in-flight probe may carry
        // pre-claim usage — so retry until this refresh actually runs (bounded).
        var codexResetServices: [String: CodexResetClaimService] = [:]
        for codex in providers.compactMap({ $0 as? CodexProvider }) {
            let providerID = codex.provider.id
            codexResetServices[providerID] = CodexResetClaimService(
                authStore: codex.authStore,
                usageClient: codex.usageClient,
                refreshAfterClaim: { [weak dataStore, enablement] in
                    // 300 1s waits outlast both Codex's request chain (~45s) and the store's 150s
                    // refresh deadline plus any hung-refresh straggler hold (where probes return
                    // `.skipped`). Retry up to 3 transient `.failed` probes before logging loudly so
                    // post-claim meters do not silently stay stale behind a success banner.
                    var failures = 0
                    for attempt in 0..<300 {
                        guard let dataStore, !Task.isCancelled, enablement.isEnabled(providerID) else { return }
                        switch await dataStore.refresh(providerID: providerID, force: true) {
                        case .refreshed, .cacheHit, .backedOff:
                            return
                        case .failed:
                            failures += 1
                            guard failures < 3 else {
                                AppLog.error(LogTag.plugin("codex"), "\(providerID) post-claim refresh failed \(failures) times; meters may lag until the next cycle")
                                return
                            }
                            do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        case .skipped:
                            AppLog.info(LogTag.plugin("codex"), "\(providerID) post-claim refresh waiting out an in-flight refresh (attempt \(attempt + 1))")
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        }
                    }
                    AppLog.error(LogTag.plugin("codex"), "\(providerID) post-claim refresh kept being skipped; meters may lag until the next cycle")
                }
            )
        }
        self.codexResetClaims = CodexResetClaimRouter(servicesByProviderID: codexResetServices)

        self.transparency = PopoverTransparencyStore()
        self.privacy = MenuBarPrivacyStore(userPresence: userPresence)
        self.localAPI = LocalUsageServer(state: { [layout, enablement, dataStore, accounts] in
            LocalUsageAPI.State(
                enabledOrderedIDs: layout.orderedProviderIDs().filter { enablement.isEnabled($0) },
                knownIDs: Set(registry.providers.map(\.id)),
                snapshots: dataStore.snapshots,
                limitDescriptors: registry.limitDescriptorsByProvider,
                errors: dataStore.providerErrors
            )
            // API output is human-read too: resolve card titles at respond time so renames show,
            // exactly like every UI surface.
            .resolvingDisplayNames(accounts.resolvedDisplayNamesByCardID)
        })
        self.refreshTask = Self.startPeriodicRefresh(dataStore: dataStore, presence: userPresence)
        self.resetNotificationTask = ResetExpiryNotificationMonitor(
            settings: notificationSettings, dataStore: dataStore
        ).start()
        localAPI.start()
        // Become the notification-center delegate so banners show while frontmost — a menu-bar accessory
        // effectively always is. Notification authorization is requested the first time a trigger is
        // turned on in Settings, not at launch — triggers default off. No-op under tests.
        AppNotifications.shared.registerAsDelegate()
    }

    deinit {
        refreshTask.cancel()
        resetNotificationTask.cancel()
        seedTask?.cancel()
        newProviderTask?.cancel()
        shellEnvironmentSnapshotTask.cancel()
    }

    /// The name a card renders under right now — the app-side face of the one resolver
    /// (`ProviderAccountsStore.resolvedDisplayName`). Live: a rename in the account registry
    /// re-titles the card everywhere without a relaunch. Non-account providers (no record) keep
    /// their static display name; `Provider.displayName` itself only ever carries the derived
    /// default, so the fallback can never be a stale rename.
    func displayName(for provider: Provider) -> String {
        accounts.resolvedDisplayName(cardID: provider.id) ?? provider.displayName
    }

    /// Whether the card has an account record a rename can attach to (accounts-model families only,
    /// and only once the account's identity has been observed at least once).
    func canRename(_ providerID: String) -> Bool {
        accounts.record(backingCardID: providerID) != nil
    }

    /// Re-runs first-launch credential detection on demand — the enablement half of the Customize
    /// "Reset All" action (`LayoutStore.resetToDefault` handles metrics, order, pins, and expansion).
    /// Delegates to `FirstRunSeeder.reseed`; returns its detection task so callers can await it.
    @discardableResult
    func reseedEnabledProviders() -> Task<Void, Never> {
        FirstRunSeeder.reseed(providers: providers, enablement: enablement)
    }

    /// Refreshes on launch and then on `RefreshSetting.interval`, honoring cache and failure backoff.
    ///
    /// Subscribes to `RefreshWakeSignal` before the first pass so enablement changes landing mid-pass
    /// are buffered and wake the loop immediately. The signal observes only
    /// `ProviderEnablementStore.didChangeNotification` (not `UserDefaults.didChangeNotification`) so
    /// unrelated cache or Sparkle writes never trigger extra passes.
    private static func startPeriodicRefresh(
        dataStore: WidgetDataStore,
        presence: UserPresenceMonitor
    ) -> Task<Void, Never> {
        Task {
            let wakeSignal = RefreshWakeSignal()
            while !Task.isCancelled {
                await presence.waitUntilActive()
                guard !Task.isCancelled else { return }
                await dataStore.refreshAll()
                // Re-evaluate quota pace milestones every tick — after the refresh so it sees fresh data,
                // and on every loop (not just on a fetch) so pace worsening from elapsed time alone still
                // alerts even with the popover closed.
                await dataStore.evaluateNotifications()
                await wakeSignal.waitForWake(timeout: RefreshSetting.interval, presence: presence)
            }
        }
    }
}
