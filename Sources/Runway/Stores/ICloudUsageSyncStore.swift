import Foundation
import SystemConfiguration
import Observation

struct UsageHistoryLoadResult: Sendable {
    var documents: [UsageHistoryDocument]
    var invalidRecordMessages: [String]
}

/// One device's complete published payload: the history document Macs merge, plus the rendered
/// snapshot document the iOS companion reads. Written together, deleted together.
struct DeviceSyncRecord: Sendable {
    var history: UsageHistoryDocument
    var snapshot: DeviceSnapshotDocument
}

private struct DeviceIdentityResolution: Sendable {
    var id: String
    var error: String?
    var isProvisional: Bool
    /// True only when the current file and saved preference were absent and a legacy Keychain read
    /// was the step that failed. Other provisional states need storage repair, not another prompt.
    var canRecoverLegacyIdentity: Bool
}

protocol UsageCloudStoring: Sendable {
    func loadDocuments() async throws -> UsageHistoryLoadResult
    func write(_ deviceRecord: DeviceSyncRecord) async throws
    func delete(deviceID: String) async throws
}

@MainActor
@Observable
final class ICloudUsageSyncStore {
    private static let enabledKey = "runway.icloudSync.enabled.v1"
    private static let deviceIDKey = "runway.icloudSync.deviceID.v1"
    /// Set when an opt-out could not remove this Mac's record because its identity was unresolvable.
    /// Persisted, because the retry has to survive a relaunch: sync is off, so nothing else runs.
    private static let pendingOptOutKey = "runway.icloudSync.pendingOptOutDeletion.v1"

    private let defaults: UserDefaults
    private let cloudStore: any UsageCloudStoring
    private var identityError: String?
    /// True when this Mac's durable sync identity could not be established — the legacy lookup was
    /// indeterminate and no saved id existed, so `deviceID` is a freshly minted UUID that may
    /// duplicate a record this Mac already published under its real id. Reads and the UI carry on;
    /// only publishing is withheld, because a publish is what creates the duplicate.
    private var identityIsProvisional: Bool
    private var legacyIdentityRecoveryAvailable: Bool
    /// The store used to resolve this Mac's identity, kept so a provisional identity can be retried
    /// once identity storage or a legacy Keychain item becomes readable, rather than staying stuck
    /// until relaunch.
    private let deviceIDStore: any ICloudDeviceIDStoring
    /// An opt-out that couldn't delete this Mac's record yet. Retried at launch — sync being off
    /// means nothing else would ever come back for it.
    private var pendingOptOutDeletion: Bool
    private let dataStore: WidgetDataStore
    private let writeDebounce: Duration
    /// How often to check the private database for peer updates while sync is on. CloudKit has no
    /// push channel in this always-running menu-bar app (no APNs entitlement), so a simple poll —
    /// matched to the five-minute refresh cadence — is the delivery mechanism. `nil` disables
    /// polling (tests drive reloads directly).
    private let pollInterval: Duration?
    @ObservationIgnored private let userPresence: UserPresenceMonitor?
    private var writeTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var syncActivityCount = 0
    private var writeInProgress = false
    private var writeQueued = false
    private var enabledTransitionGeneration = 0
    private var reloadGeneration = 0

    private(set) var deviceID: String
    let deviceName: String
    var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.enabledKey)
            enabledTransitionGeneration += 1
            let generation = enabledTransitionGeneration
            if enabled {
                clearPendingOptOut()
            } else {
                tearDownDisabledState()
            }
            Task { await applyEnabledChange(generation: generation) }
        }
    }
    private(set) var isSyncing = false
    /// Read and write failures are tracked separately so a healthy five-minute poll read can never
    /// hide a failed save: this device's record stays stale until a write succeeds, and Settings
    /// must keep saying so.
    private var readError: String?
    private var writeError: String?
    var serviceError: String? { writeError ?? readError ?? identityError }
    var canRecoverIdentity: Bool { identityIsProvisional && legacyIdentityRecoveryAvailable }
    /// Warning surfaced while sync is disabled (for example, a pending opt-out deletion whose
    /// identity is still unresolved or failed to delete).
    var disabledStateWarning: String? {
        guard !enabled, pendingOptOutDeletion else { return identityIsProvisional ? identityError : nil }
        // A resolved identity means the deletion itself failed (iCloud offline, say). Blaming the
        // identity store there would send the user after the wrong thing entirely.
        guard identityIsProvisional else {
            return writeError
                ?? "Couldn’t remove this Mac’s synced data from iCloud yet. Runway will retry later."
        }
        return "Couldn’t remove this Mac’s synced data from iCloud yet. "
            + "Runway will retry once sync access is restored."
    }
    private(set) var invalidRecordMessages: [String] = []
    private(set) var documents: [UsageHistoryDocument] = []

    init(
        dataStore: WidgetDataStore,
        defaults: UserDefaults = .standard,
        cloudStore: any UsageCloudStoring = CloudKitUsageHistoryStore(),
        deviceIDStore: any ICloudDeviceIDStoring = KeychainICloudDeviceIDStore(),
        writeDebounce: Duration = .seconds(3),
        pollInterval: Duration? = .seconds(300),
        optOutRetryDelays: [Duration] = [.seconds(60), .seconds(300), .seconds(900), .seconds(1800)],
        userPresence: UserPresenceMonitor? = nil
    ) {
        self.dataStore = dataStore
        self.defaults = defaults
        self.cloudStore = cloudStore
        self.writeDebounce = writeDebounce
        self.pollInterval = pollInterval
        self.optOutRetryDelays = optOutRetryDelays
        self.userPresence = userPresence
        let identity = Self.resolveDeviceID(defaults: defaults, store: deviceIDStore)
        self.deviceID = identity.id
        self.identityError = identity.error
        self.identityIsProvisional = identity.isProvisional
        self.legacyIdentityRecoveryAvailable = identity.canRecoverLegacyIdentity
        self.deviceIDStore = deviceIDStore
        self.pendingOptOutDeletion = defaults.bool(forKey: Self.pendingOptOutKey)
        // `SCDynamicStoreCopyComputerName` reads the local SystemConfiguration store directly;
        // `Host.current().localizedName` can trigger blocking DNS/mDNS lookups on the main thread.
        self.deviceName = (SCDynamicStoreCopyComputerName(nil, nil) as String?)
            ?? ProcessInfo.processInfo.hostName
        // On by default: a fresh install starts syncing; only a user's explicit choice is stored.
        self.enabled = (defaults.object(forKey: Self.enabledKey) as? Bool) ?? true
        dataStore.onLocalStateChanged = { [weak self] in self?.scheduleWrite() }
        if enabled {
            clearPendingOptOut()
            let generation = enabledTransitionGeneration
            Task { await applyEnabledChange(generation: generation) }
        } else if pendingOptOutDeletion {
            // Sync is off, so nothing else would ever come back for this: finish the opt-out the
            // moment the identity is knowable again.
            startPendingOptOutRetries()
        }
    }

    /// Cancels any pending opt-out deletion loop and clears its persisted flag when sync is enabled.
    private func clearPendingOptOut() {
        optOutRetryTask?.cancel()
        optOutRetryTask = nil
        pendingOptOutDeletion = false
        defaults.set(false, forKey: Self.pendingOptOutKey)
    }

    /// Synchronously clears local peer state and stops background work when sync turns off.
    private func tearDownDisabledState() {
        writeTask?.cancel()
        stopPolling()
        reloadGeneration += 1
        dataStore.clearPeerHistoryDocuments()
        documents = []
        invalidRecordMessages = []
    }

    /// Keeps trying a stranded opt-out on its own schedule. The local-state callback fires only
    /// when a provider actually refreshed or failed, so a Mac with every provider disabled — or one
    /// sitting on cached results — would otherwise get no retry signal at all until it relaunched.
    private func startPendingOptOutRetries() {
        optOutRetryTask?.cancel()
        optOutRetryTask = Task { [weak self] in
            await self?.retryPendingOptOutDeletion()
            // Backs off, then keeps trying at the final interval for as long as the opt-out is
            // still pending. Exhausting the list would strand the record for the rest of a session
            // in this always-running app if identity storage or iCloud only came back later. The loop
            // ends when the flag clears, which is how a completed deletion stops it — a retry must
            // never cancel the task it is itself running inside.
            var index = 0
            while let delay: Duration = {
                guard let self, !self.enabled, self.pendingOptOutDeletion, !self.optOutRetryDelays.isEmpty else {
                    return nil
                }
                return self.optOutRetryDelays[min(index, self.optOutRetryDelays.count - 1)]
            }() {
                index += 1
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, !self.enabled, self.pendingOptOutDeletion else { return }
                await self.retryPendingOptOutDeletion()
            }
        }
    }

    /// Completes an opt-out that couldn't identify this Mac earlier. No-op while the identity is
    /// still provisional — the flag stays set and a later attempt tries again.
    private func retryPendingOptOutDeletion() async {
        guard !enabled, pendingOptOutDeletion, !isRetryingOptOut else { return }
        isRetryingOptOut = true
        defer { isRetryingOptOut = false }
        resolveIdentityIfNeeded()
        guard !enabled, pendingOptOutDeletion, !identityIsProvisional else { return }
        AppLog.info(.config, "retrying an iCloud opt-out that could not complete earlier")
        guard await deleteOwnRecord() else { return }
        AppLog.info(.config, "iCloud opt-out completed: this Mac's record was removed")
        // The user can re-enable while this delete is in flight; without republishing, that late
        // delete would leave an enabled Mac missing until some other change schedules a write.
        // Same race the normal disable path already guards.
        if enabled {
            await writeNow()
        }
    }

    /// Persists the pending opt-out intent before attempting deletion so failures or crashes retry
    /// until this Mac's CloudKit record is removed. Returns whether deletion succeeded.
    @discardableResult
    private func deleteOwnRecord() async -> Bool {
        let startGeneration = enabledTransitionGeneration
        defaults.set(true, forKey: Self.pendingOptOutKey)
        pendingOptOutDeletion = true
        do {
            try await cloudStore.delete(deviceID: deviceID)
            // Only clear pending opt-out state if a newer toggle has not started another cycle.
            if enabledTransitionGeneration == startGeneration {
                defaults.set(false, forKey: Self.pendingOptOutKey)
                pendingOptOutDeletion = false
                if !enabled {
                    readError = nil
                    writeError = nil
                }
            }
            return true
        } catch {
            if enabled {
                clearPendingOptOut()
                return false
            }
            report(error, .disable)
            // Already inside the retry loop? It will come back on its own schedule; starting
            // another would cancel the task this call is running in.
            if !isRetryingOptOut {
                startPendingOptOutRetries()
            }
            return false
        }
    }

    var displayedDocuments: [UsageHistoryDocument] {
        documents.sorted { lhs, rhs in
            if lhs.deviceID == deviceID { return true }
            if rhs.deviceID == deviceID { return false }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    func scheduleWrite() {
        guard enabled else {
            // With sync off there is no polling and no write loop, so this callback is the only
            // recurring signal left. Use it to finish an opt-out whose identity was unknowable
            // earlier, instead of stranding the record until the next launch.
            if pendingOptOutDeletion, !isRetryingOptOut {
                Task { await retryPendingOptOutDeletion() }
            }
            return
        }
        writeTask?.cancel()
        writeTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: writeDebounce)
            guard !Task.isCancelled else { return }
            await writeNow()
        }
    }

    private func applyEnabledChange(generation: Int) async {
        guard generation == enabledTransitionGeneration else { return }
        if enabled {
            clearPendingOptOut()
            resolveIdentityIfNeeded()
            startPolling()
            await reload()
            guard enabled, generation == enabledTransitionGeneration else { return }
            await writeNow()
        } else {
            tearDownDisabledState()
            // A provisional id is not the id this Mac published under, so deleting it would remove
            // nothing and quietly strand the real record — and turning sync off also stops the
            // retries that would have resolved it. Try once more, and say so if it still can't.
            resolveIdentityIfNeeded()
            guard !identityIsProvisional else {
                AppLog.warn(.config, "iCloud opt-out could not remove this Mac's record: its sync identity is unresolved")
                defaults.set(true, forKey: Self.pendingOptOutKey)
                pendingOptOutDeletion = true
                identityError = "Couldn’t remove this Mac’s synced data from iCloud yet. "
                    + "Runway will remove it once sync access is restored."
                startPendingOptOutRetries()
                return
            }
            // A failure here is remembered and retried by deleteOwnRecord; sync is off, Settings
            // only renders errors for the enabled state, and nothing else comes back for it.
            guard await deleteOwnRecord() else { return }
            // Re-enabling can race this deletion: if the toggle came back on while the delete was
            // in flight, publish again so a late-landing delete cannot leave an enabled Mac's
            // record missing until the next refresh batch.
            if enabled {
                await writeNow()
            } else if generation == enabledTransitionGeneration {
                readError = nil
                writeError = nil
            }
            // After the republish, never before: only cancel if no newer disable armed a fresh retry loop.
            if generation == enabledTransitionGeneration {
                optOutRetryTask?.cancel()
                optOutRetryTask = nil
            }
        }
    }

    /// Serializes CloudKit saves so overlapping writes fold into one queued rerun instead of
    /// letting an older payload overwrite a newer one.
    private func writeNow() async {
        guard enabled else { return }
        if writeInProgress {
            writeQueued = true
            return
        }
        writeInProgress = true
        repeat {
            writeQueued = false
            await performWrite()
        } while writeQueued && enabled
        writeInProgress = false
    }

    private func performWrite() async {
        guard enabled else { return }
        // Retry provisional identity resolution before publishing so this Mac does not publish
        // under a temporary ID. Non-provisional persistence errors retry on the poll/enable cadence.
        if identityIsProvisional {
            resolveIdentityIfNeeded()
        }
        guard !identityIsProvisional else {
            AppLog.warn(.config, "iCloud publish skipped: this Mac's sync identity is unresolved")
            return
        }
        await withSyncActivity {
            let updatedAt = Date()
            let deviceRecord = DeviceSyncRecord(
                history: dataStore.localHistoryDocument(
                    deviceID: deviceID,
                    deviceName: deviceName,
                    updatedAt: updatedAt
                ),
                snapshot: dataStore.localSnapshotDocument(
                    deviceID: deviceID,
                    deviceName: deviceName,
                    updatedAt: updatedAt
                )
            )
            do {
                try await cloudStore.write(deviceRecord)
                // Disabling can run while the write is in flight. If it did, remove the
                // just-finished record as well so this Mac cannot reappear in peers after opting
                // out — through deleteOwnRecord, so a failure here is persisted and retried rather
                // than leaving the user believing the opt-out succeeded.
                guard enabled else {
                    await deleteOwnRecord()
                    return
                }
                writeError = nil
                AppLog.info(.config, "iCloud history write ok (device \(deviceID))")
                await reload()
            } catch {
                guard enabled else { return }
                report(error, .write)
            }
        }
    }

    /// The poll and the post-write reload can overlap at their network awaits; the generation
    /// check lets only the newest-started read publish, so a slow stale response can never
    /// replace fresher peer state (or report an outdated error). Internal for the staleness test.
    func reload() async {
        guard enabled else { return }
        await withSyncActivity {
            reloadGeneration += 1
            let generation = reloadGeneration
            do {
                let result = try await cloudStore.loadDocuments()
                // A read that began while enabled must not restore peer state after sync was
                // disabled, and a superseded read must not publish over a newer one.
                guard enabled, generation == reloadGeneration else { return }
                documents = UsageHistoryDocument.newestByDevice(result.documents)
                invalidRecordMessages = result.invalidRecordMessages
                // While the identity is provisional, this Mac's own record cannot be identified
                // for deduplication, so display the peer list without merging peer histories.
                dataStore.setPeerHistoryDocuments(
                    identityIsProvisional ? [] : result.documents,
                    ownDeviceID: deviceID
                )
                readError = result.invalidRecordMessages.isEmpty
                    ? nil
                    : "Runway couldn’t read some synced usage data. Check the log for details."
                AppLog.info(
                    .config,
                    "iCloud history loaded \(documents.count) device record(s), \(invalidRecordMessages.count) invalid"
                )
            } catch {
                guard enabled, generation == reloadGeneration else { return }
                report(error, .read)
            }
        }
    }

    private func withSyncActivity(_ operation: () async -> Void) async {
        syncActivityCount += 1
        isSyncing = true
        await operation()
        syncActivityCount -= 1
        isSyncing = syncActivityCount > 0
    }

    /// Explicit, user-attended recovery for either prior Keychain identity. Automatic launch, poll,
    /// and write paths remain metadata/cache-only; only this Settings action may raise an approval
    /// dialog for an old item.
    func recoverIdentity() async {
        guard canRecoverIdentity else { return }
        syncActivityCount += 1
        isSyncing = true
        let store = deviceIDStore
        let savedDeviceID = defaults.string(forKey: Self.deviceIDKey)
        let identity = await loadOffMainActor {
            Self.resolveDeviceID(
                savedDeviceID: savedDeviceID,
                store: store,
                allowLegacyInteraction: true
            )
        }
        syncActivityCount -= 1
        isSyncing = syncActivityCount > 0

        guard !identity.isProvisional else {
            identityError = identity.error
            legacyIdentityRecoveryAvailable = identity.canRecoverLegacyIdentity
            return
        }
        AppLog.info(.config, "iCloud sync identity recovered by explicit user action")
        deviceID = identity.id
        defaults.set(identity.id, forKey: Self.deviceIDKey)
        identityError = identity.error
        identityIsProvisional = false
        legacyIdentityRecoveryAvailable = false
        if enabled {
            await writeNow()
        } else if pendingOptOutDeletion {
            await retryPendingOptOutDeletion()
        }
    }

    /// Guards against a second retry starting while one is in flight — every local state change
    /// calls `scheduleWrite`, and a slow CloudKit delete would otherwise stack up duplicates.
    private var isRetryingOptOut = false
    private var optOutRetryTask: Task<Void, Never>?
    /// Backoff after the immediate attempt. Deletion is idempotent, so a few widely spaced retries
    /// cost nothing and cover the realistic recoveries — identity storage or iCloud coming
    /// back — without spinning.
    private let optOutRetryDelays: [Duration]

    private enum SyncOperation: String { case read, write, disable }

    private func report(_ error: Error, _ operation: SyncOperation) {
        switch operation {
        case .read: readError = error.localizedDescription
        case .write, .disable: writeError = error.localizedDescription
        }
        AppLog.warn(.config, "iCloud history \(operation.rawValue) failed: \(error.localizedDescription)")
    }

    /// Re-run identity resolution while provisional or while an identity persistence error is active.
    /// A provisional identity adopts the real id on success; a non-provisional identity keeps its
    /// active `deviceID` for this session and only refreshes `identityError` so it never splits into
    /// a phantom peer mid-session.
    private func resolveIdentityIfNeeded() {
        guard identityIsProvisional || identityError != nil else { return }
        let identity = Self.resolveDeviceID(defaults: defaults, store: deviceIDStore)
        if identity.isProvisional {
            identityError = identity.error
            legacyIdentityRecoveryAvailable = identity.canRecoverLegacyIdentity
            return
        }
        if identityIsProvisional {
            AppLog.info(.config, "iCloud sync identity resolved; publishing resumes")
            deviceID = identity.id
            identityIsProvisional = false
            legacyIdentityRecoveryAvailable = false
        }
        identityError = identity.error
    }

    private static func resolveDeviceID(
        defaults: UserDefaults,
        store: any ICloudDeviceIDStoring
    ) -> DeviceIdentityResolution {
        let identity = resolveDeviceID(
            savedDeviceID: defaults.string(forKey: deviceIDKey),
            store: store,
            allowLegacyInteraction: false
        )
        if !identity.isProvisional {
            defaults.set(identity.id, forKey: deviceIDKey)
        }
        return identity
    }

    nonisolated private static func resolveDeviceID(
        savedDeviceID: String?,
        store: any ICloudDeviceIDStoring,
        allowLegacyInteraction: Bool
    ) -> DeviceIdentityResolution {
        let saved = normalizedDeviceID(savedDeviceID)
        var legacyRecoveryFailed = false
        do {
            let stored = try store.readDeviceID()
            if let stored {
                // Present but not a UUID is a corrupt identity, not an absent one. Falling through
                // would mint a fresh id and publish a second record for a Mac that already has one,
                // so this fails into the provisional path exactly like an unreadable item.
                guard let normalized = normalizedDeviceID(stored) else {
                    throw KeychainError.readFailed("This Mac’s saved iCloud Sync ID is invalid.")
                }
                return DeviceIdentityResolution(
                    id: normalized, error: nil, isProvisional: false, canRecoverLegacyIdentity: false
                )
            }

            // Seed the private file from the saved preference when present; fall back to legacy
            // Keychain recovery only when both the file and preference are absent.
            if let saved {
                try store.writeDeviceID(saved)
                return DeviceIdentityResolution(
                    id: saved, error: nil, isProvisional: false, canRecoverLegacyIdentity: false
                )
            }
            // Same rule the current file follows: a legacy value that is present but not a UUID is a
            // corrupt identity, not an absent one. Normalizing it to nil here would fall through to
            // the fresh-install path below and mint a replacement, overwriting the evidence that
            // this Mac already published under an id we failed to recover.
            let migrated: String?
            do {
                migrated = try store.migrateLegacyDeviceID(allowInteraction: allowLegacyInteraction)
            } catch {
                legacyRecoveryFailed = true
                throw error
            }
            if let migrated {
                guard let normalized = normalizedDeviceID(migrated) else {
                    throw KeychainError.readFailed("This Mac’s saved iCloud Sync ID is invalid.")
                }
                return DeviceIdentityResolution(
                    id: normalized, error: nil, isProvisional: false, canRecoverLegacyIdentity: false
                )
            }

            let id = UUID().uuidString.lowercased()
            try store.writeDeviceID(id)
            return DeviceIdentityResolution(
                id: id, error: nil, isProvisional: false, canRecoverLegacyIdentity: false
            )
        } catch {
            AppLog.warn(.config, "iCloud device identity failed: \(error.localizedDescription)")
            if let saved {
                // A known id: publishing under it is still correct, it just isn't durable against a
                // preferences reset.
                return DeviceIdentityResolution(
                    id: saved,
                    error: "Couldn’t save this Mac’s iCloud Sync ID. "
                        + "Resetting preferences may list this Mac twice.",
                    isProvisional: false,
                    canRecoverLegacyIdentity: false
                )
            }
            // Nothing to go on: any id minted here can duplicate a record this Mac already
            // published. Keep it out of the defaults and out of the cloud until the lookup works.
            return DeviceIdentityResolution(
                id: UUID().uuidString.lowercased(),
                error: "Couldn’t identify this Mac for iCloud Sync. "
                    + "Usage won’t sync until local storage is available.",
                isProvisional: true,
                canRecoverLegacyIdentity: legacyRecoveryFailed
            )
        }
    }

    nonisolated private static func normalizedDeviceID(_ value: String?) -> String? {
        guard let value, UUID(uuidString: value) != nil else { return nil }
        return value.lowercased()
    }

    private func startPolling() {
        guard let pollInterval, pollTask == nil else { return }
        let userPresence = self.userPresence
        pollTask = Task { [weak self, userPresence] in
            while !Task.isCancelled {
                if let userPresence {
                    await userPresence.sleepWhileActive(
                        for: pollInterval,
                        tolerance: .seconds(15),
                        systemWakeSettle: .seconds(2)
                    )
                } else {
                    try? await Task.sleep(for: pollInterval)
                }
                guard !Task.isCancelled, let self else { return }
                if userPresence?.isAway == true { continue }
                // A Mac with every provider disabled never fires the local-state callback, so this
                // poll is the only recurring signal that would notice identity storage coming back.
                // Without it a provisional identity stays provisional — and publishing stays off —
                // until an unrelated setting change or a relaunch.
                if identityIsProvisional || identityError != nil {
                    let wasProvisional = identityIsProvisional
                    resolveIdentityIfNeeded()
                    if wasProvisional, !identityIsProvisional {
                        await writeNow()
                    }
                }
                await self.reload()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
}
