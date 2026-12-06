import Foundation

/// Why a coordinated Keychain read failed. Each case maps to a distinct UI state: a deferred read
/// is neutral (the automatic path refuses to read foreign secrets, offering a Connect action),
/// a denial shows a warning naming the approval fix, and an unreadable keychain cannot be fixed by
/// ACL approval.
enum KeychainReadFailure: Equatable, Sendable {
    /// The item exists, but the automatic path did not request its secret; only a manual
    /// (user-attended) read may. Neither an error nor a denial.
    case manualReadDeferred
    /// securityd rejected an attempted secret read: the item's ACL denies Runway, or the user
    /// declined the approval dialog.
    case permissionDenied
    /// The keychain itself could not be inspected (locked login keychain, errSecIO, wedged
    /// securityd). Approval cannot fix this.
    case unreadable
}

/// Process-wide coordinator for foreign ACL-protected Keychain reads (`SecurityKeychainAccessor`
/// and Safe Storage via `externalRead`; Runway-owned state lives in Application Support):
///
/// - **Change-gated manual reads:** manual actions cache secrets in memory; automatic refreshes
///   check non-secret attribute fingerprints and reuse unchanged entries without reading secrets.
/// - **Single-flight:** concurrent readers share one flight per item bounded by `inFlightWait`;
///   timed-out background callers return `.unavailable`, while interactive callers proceed.
/// - **Circuit breaker:** after a failure or denial, non-interactive reads return `.unavailable`
///   locally without touching Keychain until `revalidateAfter` elapses (which also catches
///   fingerprint changes) or a manual read succeeds.
final class KeychainReadCoordinator: @unchecked Sendable {
    static let shared = KeychainReadCoordinator()

    private struct Key: Hashable {
        var service: String
        var account: String?
    }

    /// Identifies one in-flight read. Passed to the read closure so anything it observes —
    /// UI-gate contention, the failing `OSStatus` — is attributed to that read and travels with
    /// its sequenced outcome, instead of being left in an item-wide side channel that a concurrent
    /// read could consume.
    struct ReadTicket {
        fileprivate let sequence: Int
    }

    private struct Entry {
        /// Fingerprint the cached outcome belongs to. `nil` (the probe failed or was skipped) never
        /// matches the change-gated cache path.
        var fingerprint: String?
        /// Whether an explicit user action produced this value. Only such an entry may answer a
        /// caller that timed out behind a stuck flight: that stuck read may be fetching a rotation
        /// of this very secret, and a background value — which can also carry a nil fingerprint
        /// when its probe failed — gives no reason to believe it is still current.
        var fromUserAction: Bool = false
        /// Last successful read. A value produced by an explicit user action is served for the
        /// process lifetime while the fingerprint remains unchanged; other outcome ages stay
        /// bounded by `revalidateAfter`.
        var value: NonInteractiveKeychainRead?
        /// Tripped by a failed/denied read; answers `.unavailable` without touching the Keychain
        /// until revalidation is due or an interactive read succeeds.
        var tripped: Bool
        var updatedAt: Date
    }

    private let condition = NSCondition()
    private var entries: [Key: Entry] = [:]
    /// Start ticket per read so stores order by read start rather than finish time, preventing an
    /// older wedged read from clobbering a newer recovery.
    private var nextSequence = 0
    /// Start ticket of the read whose outcome each item currently holds.
    private var storedSequences: [Key: Int] = [:]
    private var inFlight: Set<Key> = []
    /// Last failure category per item, captured from the read outcome because tripped items bypass
    /// subsequent probes.
    private var lastFailureCategories: [Key: KeychainReadFailure] = [:]
    /// Read tickets cancelled while queued before reaching `securityd`, keyed by read rather than
    /// item so one read's cancellation never masks a concurrent read's failure.
    private var contendedSequences: Set<Int> = []
    /// Failure categories observed by in-flight reads before storing their outcome.
    private var pendingCategories: [Int: KeychainReadFailure] = [:]
    private let inFlightWait: TimeInterval
    private let revalidateAfter: TimeInterval
    private let now: @Sendable () -> Date

    init(
        inFlightWait: TimeInterval = 2,
        revalidateAfter: TimeInterval = 15 * 60,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.inFlightWait = inFlightWait
        self.revalidateAfter = revalidateAfter
        self.now = now
    }

    /// Background read: serves the cache when unchanged and fresh, honors the breaker, otherwise
    /// runs `read`. The fingerprint probe runs inside the same per-item flight because a wedged
    /// `securityd` blocks attribute queries as well as secret reads.
    func nonInteractiveRead(
        service: String,
        account: String?,
        fingerprint: () -> String?,
        read: (ReadTicket) -> NonInteractiveKeychainRead
    ) -> NonInteractiveKeychainRead {
        let key = Key(service: service, account: account)

        condition.lock()
        guard waitWhileInFlight(key, deadline: now().addingTimeInterval(inFlightWait)) else {
            // Someone else's read of this item has been stuck past the deadline (an open approval
            // dialog or a wedged securityd). Serve a fresh recovered value when one exists (a
            // manual read can succeed while the stale flight never returns), else report
            // unavailable — logged, because the wedged call may never produce its own diagnostic.
            let entry = entries[key]
            condition.unlock()
            // Only reuse a fresh user-action value here; a background value predates the stuck
            // flight, which may be reading a rotated secret.
            if let entry, !entry.tripped, entry.fromUserAction, let value = entry.value,
               now().timeIntervalSince(entry.updatedAt) < revalidateAfter {
                return value
            }
            AppLog.warn(.keychain, "keychain read timed out behind a stuck operation for one item; reporting unavailable")
            return .unavailable
        }
        // Breaker short-circuit before any Keychain traffic (including attribute probes) until
        // `revalidateAfter` elapses or the user triggers an interactive read.
        if let entry = entries[key], entry.tripped,
           now().timeIntervalSince(entry.updatedAt) < revalidateAfter {
            condition.unlock()
            return .unavailable
        }
        inFlight.insert(key)
        let sequence = takeSequence()
        condition.unlock()

        defer {
            condition.lock()
            inFlight.remove(key)
            condition.broadcast()
            condition.unlock()
        }

        let fingerprint = fingerprint()

        condition.lock()
        if let fingerprint,
           let entry = entries[key],
           entry.fingerprint == fingerprint
        {
            let isFresh = now().timeIntervalSince(entry.updatedAt) < revalidateAfter
            if entry.tripped, isFresh {
                condition.unlock()
                return .unavailable
            }
            // A deliberate read is the user's approval for this process to use that exact item.
            // Keep serving it as long as the metadata fingerprint proves the item has not changed;
            // expiring it here would make every Keychain-only provider require another manual
            // refresh every 15 minutes. Background-produced values remain bounded because they may
            // predate an update whose metadata timestamp collided at Keychain's coarse resolution.
            if !entry.tripped,
               (entry.fromUserAction || isFresh),
               let value = entry.value {
                condition.unlock()
                return value
            }
        }
        condition.unlock()

        let result = read(ReadTicket(sequence: sequence))

        condition.lock()
        storeIfCurrent(
            key: key,
            sequence: sequence,
            fingerprint: fingerprint,
            value: result == .unavailable ? nil : result,
            tripped: result == .unavailable
        )
        condition.unlock()
        return result
    }

    /// Explicit user-action read: reuses a fresh user-action value with a matching fingerprint (so
    /// Refresh All does not prompt twice across preparation and provider passes), otherwise calls
    /// `read`. Clears the breaker on success, trips it on denial, and proceeds past a timed-out
    /// in-flight read so manual recovery cannot hang behind a wedged background call.
    func interactiveRead(
        service: String,
        account: String?,
        fingerprint: () -> String?,
        read: (ReadTicket) throws -> String?
    ) throws -> String? {
        let key = Key(service: service, account: account)

        condition.lock()
        let acquired = waitWhileInFlight(key, deadline: now().addingTimeInterval(inFlightWait))
        if acquired {
            inFlight.insert(key)
        }
        let sequence = takeSequence()
        condition.unlock()

        defer {
            if acquired {
                condition.lock()
                inFlight.remove(key)
                condition.broadcast()
                condition.unlock()
            }
        }

        // Skip the fingerprint probe when proceeding past a stuck flight: another Security call
        // could wedge too. Storing without a fingerprint limits reuse to the stale-flight fallback.
        let fingerprint = acquired ? fingerprint() : nil

        // Only another explicit action can satisfy an explicit action. A background value may
        // predate the very credential rotation the user is trying to recover from; consuming it here
        // would turn Refresh All into a no-op. The preparation immediately preceding this provider
        // pass, by contrast, has already obtained the exact current secret under user attendance.
        condition.lock()
        if let fingerprint,
           let entry = entries[key],
           entry.fromUserAction,
           !entry.tripped,
           entry.fingerprint == fingerprint,
           now().timeIntervalSince(entry.updatedAt) < revalidateAfter,
           let cached = entry.value
        {
            condition.unlock()
            switch cached {
            case .value(let value): return value
            case .missing: return nil
            case .unavailable: break // Successful entries never store this, but keep the invariant local.
            }
        } else {
            condition.unlock()
        }

        do {
            let value = try read(ReadTicket(sequence: sequence))
            condition.lock()
            storeIfCurrent(
                key: key,
                sequence: sequence,
                fingerprint: fingerprint,
                fromUserAction: true,
                value: value.map(NonInteractiveKeychainRead.value) ?? .missing,
                tripped: false
            )
            condition.unlock()
            return value
        } catch {
            condition.lock()
            storeIfCurrent(key: key, sequence: sequence, fingerprint: fingerprint, value: nil, tripped: true)
            condition.unlock()
            throw error
        }
    }

    /// Single-flight and circuit breaker for direct `SecItemCopyMatching` secret reads (such as
    /// Claude Desktop and Sakana Safe Storage keys). Non-interactive callers throw `unavailable`
    /// without touching Security when blocked or tripped; interactive callers bypass a stuck flight
    /// and clear the breaker on success.
    func externalRead<T>(
        service: String,
        account: String?,
        interactive: Bool,
        unavailable: (_ category: KeychainReadFailure) -> Error,
        read: (ReadTicket) throws -> T
    ) throws -> T {
        let key = Key(service: service, account: account)

        condition.lock()
        let acquired = waitWhileInFlight(key, deadline: now().addingTimeInterval(inFlightWait))
        if !acquired, !interactive {
            condition.unlock()
            AppLog.warn(.keychain, "keychain read skipped behind a stuck operation for one item; reporting unavailable")
            throw unavailable(.unreadable)
        }
        if !interactive, let entry = entries[key], entry.tripped,
           now().timeIntervalSince(entry.updatedAt) < revalidateAfter {
            // Replay the original read's failure category so outages are not reported as denials.
            let category = lastFailureCategories[key] ?? .unreadable
            condition.unlock()
            throw unavailable(category)
        }
        if acquired {
            inFlight.insert(key)
        }
        let sequence = takeSequence()
        condition.unlock()

        defer {
            if acquired {
                condition.lock()
                inFlight.remove(key)
                condition.broadcast()
                condition.unlock()
            }
        }

        do {
            let value = try read(ReadTicket(sequence: sequence))
            condition.lock()
            storeIfCurrent(key: key, sequence: sequence, value: nil, tripped: false)
            condition.unlock()
            return value
        } catch {
            condition.lock()
            storeIfCurrent(key: key, sequence: sequence, value: nil, tripped: true)
            condition.unlock()
            throw error
        }
    }

    /// Must be called under `condition`'s lock. Drops the write when a newer one already landed —
    /// a stuck read finishing after a successful recovery must not re-trip the breaker — and
    /// discards entirely a cancelled read that never reached securityd. Every path (background,
    /// interactive, external) goes through this so both rules hold everywhere rather than on one
    /// path. Takes the read's start ticket.
    private func storeIfCurrent(
        key: Key,
        sequence: Int,
        fingerprint: String? = nil,
        fromUserAction: Bool = false,
        value: NonInteractiveKeychainRead?,
        tripped: Bool
    ) {
        // Consume only this read's observations even if the outcome is discarded below.
        let wasContention = contendedSequences.remove(sequence) != nil
        var category = pendingCategories.removeValue(forKey: sequence)
        // `>=` allows a read to write its own sequence while rejecting older overlapping reads.
        guard sequence >= storedSequences[key, default: Int.min] else { return }
        // A cancelled read never reached `securityd`: leave existing cache and denial state intact.
        if tripped, wasContention { return }
        storedSequences[key] = sequence
        let failed = tripped
        // Preserve a recorded denial across later unattended deferrals until either an interactive
        // read succeeds or both fingerprints are known and differ (indicating a rotated item).
        // `externalRead` records no fingerprint, so its denials clear only via interactive success.
        if failed, category == .manualReadDeferred, lastFailureCategories[key] == .permissionDenied {
            let previousFingerprint = entries[key]?.fingerprint
            let provenChanged = fingerprint != nil && previousFingerprint != nil
                && fingerprint != previousFingerprint
            if !provenChanged {
                category = .permissionDenied
            }
        }
        store(
            key: key,
            fingerprint: fingerprint,
            fromUserAction: fromUserAction,
            value: value,
            tripped: failed
        )
        // The category describes the failure just stored, so it lands with it or not at all.
        lastFailureCategories[key] = failed ? category : nil
    }

    /// Marks this read as cancelled before Security.framework rather than a real failure: tripping
    /// the breaker would lock out an item that was never attempted.
    func recordContention(_ ticket: ReadTicket) {
        condition.lock()
        contendedSequences.insert(ticket.sequence)
        condition.unlock()
    }

    /// Records why a read failed, so callers can tell "manual secret read deferred" from "the ACL
    /// denied an attempted read" from "metadata couldn't be inspected" without a follow-up probe.
    func recordFailureCategory(_ ticket: ReadTicket, category: KeychainReadFailure) {
        condition.lock()
        pendingCategories[ticket.sequence] = category
        condition.unlock()
    }

    /// Returns why the last read failed while the item's breaker is tripped, or `nil` otherwise.
    /// Checking `tripped` prevents a stale category from outliving a newer recovery.
    func lastFailureCategory(service: String, account: String?) -> KeychainReadFailure? {
        let key = Key(service: service, account: account)
        condition.lock()
        defer { condition.unlock() }
        guard entries[key]?.tripped == true else { return nil }
        return lastFailureCategories[key]
    }

    /// Bounded, single-flighted metadata query (existence or fingerprint) guarded by the breaker so
    /// probes do not pile up behind a wedged `securityd`. Returns `nil` ("unknown") when a flight
    /// times out past `inFlightWait` or the breaker is tripped. Used only by public probe entry
    /// points; internal fingerprint checks inside read paths run raw under their already-held flight.
    func probe<T>(service: String, account: String?, _ body: () -> T?) -> T? {
        let key = Key(service: service, account: account)

        condition.lock()
        guard waitWhileInFlight(key, deadline: now().addingTimeInterval(inFlightWait)) else {
            condition.unlock()
            // The wedged operation may never produce a diagnostic of its own, so an unexplained
            // "unknown" here would be the only trace of it. Same reasoning as the read paths.
            AppLog.warn(.keychain, "keychain probe timed out behind a stuck operation for one item; reporting unknown")
            return nil
        }
        // The breaker covers metadata queries as well: an item whose read just failed must not keep
        // issuing `SecItemCopyMatching` into the same wedged securityd. `nil` ("unknown") is the
        // honest answer, and callers already take their safe side on it.
        if let entry = entries[key], entry.tripped,
           now().timeIntervalSince(entry.updatedAt) < revalidateAfter {
            condition.unlock()
            return nil
        }
        inFlight.insert(key)
        condition.unlock()

        defer {
            condition.lock()
            inFlight.remove(key)
            condition.broadcast()
            condition.unlock()
        }

        return body()
    }

    /// Waits (under `condition`'s lock) while `key` has a read in flight. Returns `false` if the
    /// deadline passed with the read still stuck.
    private func waitWhileInFlight(_ key: Key, deadline: Date) -> Bool {
        while inFlight.contains(key), now() < deadline {
            condition.wait(until: deadline)
        }
        return !inFlight.contains(key)
    }

    /// Must be called under `condition`'s lock.
    private func takeSequence() -> Int {
        nextSequence += 1
        return nextSequence
    }

    /// Must be called under `condition`'s lock.
    private func store(
        key: Key,
        fingerprint: String?,
        fromUserAction: Bool,
        value: NonInteractiveKeychainRead?,
        tripped: Bool
    ) {
        entries[key] = Entry(
            fingerprint: fingerprint,
            fromUserAction: fromUserAction,
            value: value,
            tripped: tripped,
            updatedAt: now()
        )
    }
}
