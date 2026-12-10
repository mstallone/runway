import Foundation
import os

struct ProviderSnapshotCache {
    private struct Payload: Codable {
        var snapshots: [String: ProviderSnapshot]
        /// Card ID to producing account identity key (kept out of `ProviderSnapshot` so the local
        /// HTTP API wire model stays clean). Absent for providers without account identity.
        var producedByIdentityKeys: [String: String]
        /// Card ID to last check time when freshness counts from the check rather than
        /// `snapshot.refreshedAt` (e.g., carried-over rate-limited limits). Optional for compatibility.
        var checkedAt: [String: Date]?
    }

    /// In-memory mirror of the persisted payload, decoded once per instance and updated on write.
    private let memo = OSAllocatedUnfairLock<Payload?>(initialState: nil)

    /// Provider IDs written during this process session. Disk-loaded snapshots render immediately
    /// via `loadSnapshots`, but only session writes satisfy the freshness gate unless
    /// `allowsPersistedFreshness` is enabled.
    private let sessionWrites = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// Tracks deferred (`persist: false`) mirror updates vs completed disk writes so an app
    /// termination during an off-main encode still sees unpersisted data and flushes synchronously.
    private struct PersistVersions {
        var dirty: UInt64 = 0
        var persisted: UInt64 = 0
    }
    private let persistVersions = OSAllocatedUnfairLock<PersistVersions>(initialState: PersistVersions())

    private let userDefaults: UserDefaults
    private let storageKey: String
    /// Freshness window for session-written snapshots (or persisted snapshots when opted in).
    private let ttl: TimeInterval
    /// When `false`, persisted snapshots trigger one post-launch refresh regardless of age;
    /// one-shot readers set `true` for timestamp-only freshness.
    private let allowsPersistedFreshness: Bool
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        userDefaults: UserDefaults = .standard,
        // Bump the storage key suffix whenever cached snapshot shape or fields change enough to
        // require a one-time refetch on upgrade.
        storageKey: String = "runway.providerSnapshots.v9",
        ttl: TimeInterval = RefreshSetting.interval,
        allowsPersistedFreshness: Bool = false,
        now: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.ttl = ttl
        self.allowsPersistedFreshness = allowsPersistedFreshness
        self.now = now
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    /// Drops the in-memory payload mirror so the next read reloads fresh snapshots written by
    /// another process (e.g., the menu-bar app writing while `runway --watch` is open).
    func reloadFromDisk() {
        memo.withLock { $0 = nil }
    }

    /// Returns all stored snapshots for the given providers, including expired ones, for stale-while-revalidate UI.
    func loadSnapshots(providerIDs: [String]) -> [String: ProviderSnapshot] {
        let providerIDSet = Set(providerIDs)
        let loaded = loadPayload().snapshots.filter { providerID, _ in
            providerIDSet.contains(providerID)
        }
        AppLog.debug(.cache, "loaded \(loaded.count) snapshots from disk")
        return loaded
    }

    func snapshot(
        providerID: String,
        effectiveTTL: ((ProviderSnapshot, Date, TimeInterval) -> TimeInterval)? = nil
    ) -> ProviderSnapshot? {
        let payload = loadPayload()
        guard let snapshot = payload.snapshots[providerID] else { return nil }
        // Freshness requires both a trusted write (this session, unless `allowsPersistedFreshness`)
        // and age within the active TTL (normally `ttl`, extended for exhausted accounts until reset).
        let writtenThisSession = sessionWrites.withLock { $0.contains(providerID) }
        let referenceDate = payload.checkedAt?[providerID] ?? snapshot.refreshedAt
        let age = now().timeIntervalSince(referenceDate)
        let trusted = allowsPersistedFreshness || writtenThisSession
        let activeTTL = effectiveTTL?(snapshot, referenceDate, ttl) ?? ttl
        let fresh = trusted && age < activeTTL
        let reason = !trusted ? "stale (not written this session)"
            : fresh ? "fresh" : "stale"
        AppLog.debug(.cache, "\(providerID) staleness \(Int(age))s vs ttl \(Int(activeTTL))s -> \(reason)")
        return fresh ? snapshot : nil
    }

    /// Stores a snapshot along with optional account identity stamp and check timestamp.
    /// Pass `persist: false` during batch refreshes and flush once with `persistPending()`.
    func store(
        _ snapshot: ProviderSnapshot,
        producedByIdentityKey: String? = nil,
        checkedAt: Date? = nil,
        persist: Bool = true
    ) {
        guard !snapshot.lines.contains(where: \.isError) else {
            AppLog.debug(.cache, "skip write \(snapshot.providerID) (error snapshot)")
            return
        }
        AppLog.debug(.cache, "write \(snapshot.providerID)")
        sessionWrites.withLock { _ = $0.insert(snapshot.providerID) }
        var payload = loadPayload()
        payload.snapshots[snapshot.providerID] = snapshot
        // Overwrite or clear the account stamp so an unattributable write cannot inherit a prior stamp.
        payload.producedByIdentityKeys[snapshot.providerID] = producedByIdentityKey
        var checkTimes = payload.checkedAt ?? [:]
        checkTimes[snapshot.providerID] = checkedAt
        payload.checkedAt = checkTimes.isEmpty ? nil : checkTimes
        if persist {
            save(payload)
        } else {
            let updated = payload
            memo.withLock { $0 = updated }
            persistVersions.withLock { $0.dirty &+= 1 }
        }
    }

    /// Persist the in-memory mirror if any deferred `store` has not landed on disk yet.
    /// Synchronous variant used on app termination and single-provider flushes.
    func persistPending() {
        let needsSave = persistVersions.withLock { $0.dirty != $0.persisted }
        guard needsSave else { return }
        save(loadPayload())
    }

    /// Persist deferred writes by JSON-encoding the payload off the caller's actor (typically
    /// `@MainActor`) so large multi-provider histories never stall UI frames, while still awaiting
    /// completion before batch refresh returns. `persisted` only advances after `userDefaults.set`,
    /// so a quit mid-encode still triggers a synchronous save in `persistPending()`.
    @MainActor
    func persistPendingOffMain() async {
        let targetVersion: UInt64? = persistVersions.withLock { versions in
            versions.dirty != versions.persisted ? versions.dirty : nil
        }
        guard let targetVersion else { return }
        let payload = loadPayload()
        let encoded: Data? = await Task.detached(priority: .utility) {
            let encoder = Self.makeEncoder()
            do {
                return try encoder.encode(payload)
            } catch {
                AppLog.warn(.cache, "encode failed, snapshot not persisted: \(error.localizedDescription)")
                return nil
            }
        }.value
        guard let encoded else { return }
        let shouldWrite = persistVersions.withLock { versions -> Bool in
            // Skip if a newer synchronous save already persisted past this version.
            guard versions.persisted < targetVersion else { return false }
            versions.persisted = targetVersion
            return true
        }
        if shouldWrite {
            userDefaults.set(encoded, forKey: storageKey)
        }
    }

    /// Whether this provider's stored entry cannot be attributed to its current runtime source.
    /// A resolved identity requires an exact stamp match. A source that cannot inherit a previous
    /// account rejects any stamp but accepts an unstamped snapshot it produced itself. An unresolved
    /// identity keeps its cache because temporary keychain/read failures prove no account change.
    /// Every read path shares this predicate so app launch, refresh, and one-shot CLI reads agree.
    func hasStaleAccountStamp(
        providerID: String,
        currentIdentityKey: String?,
        rejectsAccountStampedCache: Bool = false
    ) -> Bool {
        let payload = loadPayload()
        guard payload.snapshots[providerID] != nil else { return false }
        if let currentIdentityKey {
            return payload.producedByIdentityKeys[providerID] != currentIdentityKey
        }
        if rejectsAccountStampedCache {
            return payload.producedByIdentityKeys[providerID] != nil
        }
        return false
    }

    /// The account identity stamped on this provider's stored entry, `nil` when there is no entry
    /// or it is unstamped.
    func producedByIdentityKey(providerID: String) -> String? {
        let payload = loadPayload()
        guard payload.snapshots[providerID] != nil else { return nil }
        return payload.producedByIdentityKeys[providerID]
    }

    private func loadPayload() -> Payload {
        if let mirror = memo.withLock({ $0 }) { return mirror }
        // Decode outside the lock so `self` is not captured inside the `@Sendable` closure.
        // The check-then-set is benign because production access is MainActor-serialized (worst case
        // under concurrent access is a redundant decode).
        let loaded = decodeStoredPayload()
        memo.withLock { $0 = loaded }
        return loaded
    }

    private func decodeStoredPayload() -> Payload {
        // Missing data is normal on first launch; corrupt payloads log a warning and drop every
        // provider's cached snapshot together so a schema break is never silent.
        guard let data = userDefaults.data(forKey: storageKey) else {
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
        do {
            return try decoder.decode(Payload.self, from: data)
        } catch {
            AppLog.warn(.cache, "cache decode failed, dropping stored snapshots: \(error.localizedDescription)")
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func save(_ payload: Payload) {
        // Update the in-memory mirror first so the running session stays current even if persistence fails.
        memo.withLock { $0 = payload }
        let targetVersion = persistVersions.withLock { versions -> UInt64 in
            versions.dirty &+= 1
            return versions.dirty
        }
        do {
            let data = try encoder.encode(payload)
            userDefaults.set(data, forKey: storageKey)
            persistVersions.withLock { versions in
                if versions.persisted < targetVersion {
                    versions.persisted = targetVersion
                }
            }
        } catch {
            AppLog.warn(.cache, "encode failed, snapshot not persisted: \(error.localizedDescription)")
        }
    }
}
