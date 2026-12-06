import Foundation
import Security

/// Reports whether this process's code signature can hold a durable macOS Keychain approval.
///
/// Certificate-backed signatures (Apple Development, Developer ID) have a stable code-signing
/// requirement so "Always Allow" survives rebuilds. Ad-hoc signatures bind to the binary's hash,
/// so every rebuild invalidates prior approvals and litters the item's ACL with dead entries.
enum ProcessCodeSignature {
    /// Evaluated once per process; a signature cannot change while the process runs.
    static let canHoldDurableKeychainApprovals: Bool = evaluate()

    private static func evaluate() -> Bool {
        // Fail open on inspection errors (and log loudly) so a signed build is never locked out
        // of connecting providers.
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            AppLog.warn(.keychain, "could not obtain this process's code object; assuming keychain approvals can persist")
            return true
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            AppLog.warn(.keychain, "could not resolve this process's static code; assuming keychain approvals can persist")
            return true
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let attributes = info as? [String: Any],
              let rawFlags = attributes[kSecCodeInfoFlags as String] as? UInt32
        else {
            AppLog.warn(.keychain, "could not inspect this process's signing information; assuming keychain approvals can persist")
            return true
        }
        return !SecCodeSignatureFlags(rawValue: rawFlags).contains(.adhoc)
    }
}
