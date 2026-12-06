import Foundation
import LocalAuthentication
import Security

/// Serializes Keychain operations that may show (`withTurn`) or must suppress (`withQuietTurn`) UI.
///
/// Ensures approval dialogs appear one at a time, queued interactive reads stay cancellation-aware,
/// and no quiet read overlaps a dialog-capable read while the process-global UI switch
/// (`LegacyKeychainUISwitch`, needed because `LAContext.interactionNotAllowed` does not suppress
/// classic login-keychain ACL dialogs) is disabled. Interactive waiters bail out after
/// `quietHolderBailout` if a quiet holder wedges in `securityd`.
enum InteractiveKeychainReadGate {
    private static let cancellationPollInterval: TimeInterval = 0.1
    private static let condition = NSCondition()
    nonisolated(unsafe) private static var nextInteractiveTicket: UInt64 = 0
    nonisolated(unsafe) private static var interactiveQueue: [UInt64] = []
    nonisolated(unsafe) private static var inFlight = false

    /// Testable seam for the process-signature check. Production consults the real signature once;
    /// tests override it so the refusal path doesn't depend on how the test runner is signed.
    nonisolated(unsafe) static var processCanHoldDurableApprovals: @Sendable () -> Bool = {
        ProcessCodeSignature.canHoldDurableKeychainApprovals
    }

    enum Turn {
        case available
        case cancelled
        /// Refused before queueing: this build's ad-hoc signature cannot hold the durable approval
        /// the dialog would grant, so showing it would only train the user to keep re-approving.
        case ephemeralSignature
    }

    /// How long a quiet read may wait behind other quiet reads before falling back to metadata-only
    /// (only hit when `securityd` is wedged).
    private static let quietWait: TimeInterval = 2
    /// How long a manual read waits behind a stuck quiet holder before bailing out as cancelled.
    /// Var only as a test seam.
    nonisolated(unsafe) static var quietHolderBailout: TimeInterval = 5
    /// Whether the gate's current holder is a quiet (suppressed-UI) turn rather than a
    /// dialog-capable one. Guarded by `condition`'s lock.
    nonisolated(unsafe) private static var quietHolder = false

    /// Acquires a quiet (UI-suppressed) turn, returning `nil` immediately if a dialog-capable read
    /// is queued or active so the process-global UI switch cannot disrupt an approval prompt. Waits
    /// up to `quietWait` behind another quiet holder, and skips the durable-signature check because
    /// no approval dialog can appear.
    static func withQuietTurn<T>(_ body: () throws -> T) rethrows -> T? {
        condition.lock()
        let deadline = Date().addingTimeInterval(quietWait)
        while inFlight, quietHolder, interactiveQueue.isEmpty, Date() < deadline {
            condition.wait(until: deadline)
        }
        if inFlight || !interactiveQueue.isEmpty {
            condition.unlock()
            return nil
        }
        inFlight = true
        quietHolder = true
        condition.unlock()
        defer {
            condition.lock()
            inFlight = false
            quietHolder = false
            condition.broadcast()
            condition.unlock()
        }
        return try body()
    }

    static func withTurn<T>(_ body: (_ turn: Turn) throws -> T) rethrows -> T {
        guard processCanHoldDurableApprovals() else {
            AppLog.warn(.keychain, "interactive keychain read refused: this build is ad-hoc signed, so an Always Allow approval would die with the next rebuild; use a signed build (script/build_and_run.sh) to connect keychain-backed providers")
            return try body(.ephemeralSignature)
        }
        condition.lock()
        let ticket = nextInteractiveTicket
        nextInteractiveTicket &+= 1
        interactiveQueue.append(ticket)
        // Waiting behind a user-attended dialog is unbounded, but waiting behind a quiet holder is
        // capped at `quietHolderBailout` so a wedged `securityd` cannot hang manual Connect forever.
        // Bailing out returns `.cancelled` without recording failure evidence.
        var quietDeadline: Date?
        while inFlight || interactiveQueue.first != ticket {
            if Task.isCancelled {
                interactiveQueue.removeAll { $0 == ticket }
                condition.broadcast()
                condition.unlock()
                AppLog.debug(.keychain, "cancelled an interactive keychain operation while it was queued")
                return try body(.cancelled)
            }
            if inFlight, quietHolder {
                let deadline = quietDeadline ?? Date().addingTimeInterval(quietHolderBailout)
                quietDeadline = deadline
                if Date() >= deadline {
                    interactiveQueue.removeAll { $0 == ticket }
                    condition.broadcast()
                    condition.unlock()
                    AppLog.warn(.keychain, "manual keychain read gave up after \(Int(quietHolderBailout))s behind a stuck background quiet read")
                    return try body(.cancelled)
                }
            } else {
                quietDeadline = nil
            }
            condition.wait(until: Date().addingTimeInterval(cancellationPollInterval))
        }
        interactiveQueue.removeFirst()
        if Task.isCancelled {
            condition.broadcast()
            condition.unlock()
            AppLog.debug(.keychain, "cancelled an interactive keychain operation before it reached Security.framework")
            return try body(.cancelled)
        }
        inFlight = true
        condition.unlock()
        defer {
            condition.lock()
            inFlight = false
            condition.broadcast()
            condition.unlock()
        }
        return try body(.available)
    }
}

/// Single call site for `SecKeychainSetUserInteractionAllowed`. Deprecated since macOS 12, but still
/// required to suppress classic login-keychain ACL dialogs for another app's items (neither
/// `kSecUseAuthenticationUI` nor `LAContext.interactionNotAllowed` suppresses them).
enum LegacyKeychainUISwitch {
    static func set(_ allowed: Bool) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(allowed)
    }
}

/// Shared core of background quiet secret reads: acquires a quiet turn, disables the process-global
/// UI switch (logging loudly if restore fails), runs one `SecItemCopyMatching` call, and classifies
/// the resulting status consistently across callers.
enum QuietKeychainSecretRead {
    enum Outcome {
        /// `errSecSuccess` — the raw secret data (decoding belongs to the caller).
        case hit(Data?)
        case missing
        /// `errSecAuthFailed`: securityd wanted to ask and was forbidden to. The user has denied
        /// nothing — the neutral deferral; a manual read remains the path to approval.
        case needsApproval
        /// `errSecInteractionNotAllowed` (a locked login keychain needing its own unlock UI) or
        /// any other failure — states approval cannot fix.
        case unreadable(OSStatus)
    }

    /// `nil` when the quiet window is unavailable — a dialog-capable operation holds or awaits the
    /// gate, or the UI switch could not be disabled. Callers fall back to metadata-only then.
    static func perform(
        query: [String: Any],
        service: String,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
        setUserInteractionAllowed: (Bool) -> OSStatus
    ) -> Outcome? {
        let outcome: Outcome?? = InteractiveKeychainReadGate.withQuietTurn { () -> Outcome? in
            let disableStatus = setUserInteractionAllowed(false)
            guard disableStatus == errSecSuccess else {
                AppLog.warn(.keychain, "failed to suppress keychain UI for quiet read of '\(service)' (status \(disableStatus))")
                return nil
            }
            defer {
                // A failed restore would leave every future approval dialog suppressed
                // process-wide — manual reads would then fail errSecAuthFailed and masquerade as
                // denials. Nothing can force the restore, but it must never fail silently.
                if setUserInteractionAllowed(true) != errSecSuccess {
                    AppLog.error(.keychain, "failed to restore keychain UI after a quiet read of '\(service)'; approval dialogs may stay suppressed until relaunch")
                }
            }
            var item: CFTypeRef?
            let status = copyMatching(query as CFDictionary, &item)
            switch status {
            case errSecSuccess:
                AppLog.debug(.keychain, "quiet read hit service=\(service)")
                return .hit(item as? Data)
            case errSecItemNotFound:
                return .missing
            case errSecAuthFailed:
                AppLog.debug(.keychain, "quiet read needs approval for service '\(service)'; manual read required")
                return .needsApproval
            case errSecInteractionNotAllowed:
                AppLog.debug(.keychain, "quiet read unavailable for service '\(service)' (keychain locked)")
                return .unreadable(status)
            default:
                AppLog.warn(.keychain, "quiet read failed for service '\(service)' (status \(status))")
                return .unreadable(status)
            }
        }
        return outcome.flatMap { $0 }
    }
}

/// Per-query UI suppression for metadata-only Keychain checks. Does not suppress classic item ACL
/// dialogs for secret reads, but prevents a locked login keychain from prompting during metadata
/// queries by failing locally with `errSecInteractionNotAllowed`.
enum NonInteractiveKeychainMetadataQuery {
    static func applying(to query: [String: Any]) -> [String: Any] {
        var query = query
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        return query
    }
}
