import Foundation
import Security

/// Fallback reader that fetches a foreign keychain secret via `/usr/bin/security` when an in-process
/// quiet read hits an item's partition-list wall (`errSecAuthFailed`).
///
/// Only runs after `helperIsSilentlyAuthorized` proves from prompt-free classic `SecKeychain*`/
/// `SecACL*` metadata that `/usr/bin/security` holds decrypt access without a passphrase and that
/// any present partition list includes `apple-tool:`, guaranteeing the subprocess never prompts
/// (items created by `security` retain its partition and ACL entry across partition rewrites). Used
/// only as a fallback, not a primary read path, because helper grants do not give Runway durable
/// in-process approval.
struct PartitionWallFallbackReader: Sendable {
    private static let helperPath = "/usr/bin/security"
    /// The partition-list ACL tag as `SecACLCopyAuthorizations` reports it (verified on
    /// macOS 26.6; the SDK exports no constant for it).
    private static let partitionListTag = "ACLAuthorizationPartitionID"

    var runner: ProcessRunning = SystemProcessRunner()
    /// Test seam; production proves authorization from the real item ACL.
    var isSilentlyAuthorized: @Sendable (String, String?) -> Bool = Self.helperIsSilentlyAuthorized

    /// The secret, or `nil` when the helper is not provably silent or the read fails. Never logs
    /// or throws the value; the caller owns caching and classification.
    func read(service: String, account: String?) -> String? {
        guard isSilentlyAuthorized(service, account) else { return nil }
        var arguments = ["find-generic-password", "-s", service]
        if let account {
            arguments += ["-a", account]
        }
        arguments.append("-w")
        guard let result = try? runner.run(
            executable: Self.helperPath,
            arguments: arguments,
            environment: [:],
            timeout: 5
        ), result.succeeded else {
            AppLog.warn(.keychain, "partition-wall fallback read failed for service '\(service)'")
            return nil
        }
        var output = result.stdout
        if output.hasSuffix("\n") {
            output.removeLast()
        }
        return output
    }

    /// Whether the item's own ACL proves the helper reads it silently: a decrypt entry that names
    /// the helper (or admits any app) with no passphrase requirement, and a partition list — when
    /// one exists — that includes `apple-tool:`. Every call here is metadata-only; a data-protection
    /// item (no classic item ref) or any inspection failure answers `false`, never a guess.
    static func helperIsSilentlyAuthorized(service: String, account: String?) -> Bool {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnRef as String: true,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        var itemRef: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &itemRef) == errSecSuccess,
              let itemRef,
              CFGetTypeID(itemRef) == SecKeychainItemGetTypeID()
        else {
            return false
        }
        let item = unsafeDowncast(itemRef, to: SecKeychainItem.self)
        var accessRef: SecAccess?
        guard SecKeychainItemCopyAccess(item, &accessRef) == errSecSuccess, let accessRef else {
            return false
        }
        var aclListRef: CFArray?
        guard SecAccessCopyACLList(accessRef, &aclListRef) == errSecSuccess,
              let acls = aclListRef as? [SecACL]
        else {
            return false
        }

        var helperMayDecryptSilently = false
        for acl in acls {
            let authorizations = (SecACLCopyAuthorizations(acl) as? [String]) ?? []
            var appsRef: CFArray?
            var descriptionRef: CFString?
            var promptSelector = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &appsRef, &descriptionRef, &promptSelector) == errSecSuccess else {
                return false
            }
            if authorizations.contains(kSecACLAuthorizationDecrypt as String) {
                guard !promptSelector.contains(.requirePassphase) else { continue }
                guard let apps = appsRef as? [SecTrustedApplication] else {
                    // A nil application list authorizes every app.
                    helperMayDecryptSilently = true
                    continue
                }
                for app in apps {
                    var dataRef: CFData?
                    guard SecTrustedApplicationCopyData(app, &dataRef) == errSecSuccess,
                          let data = dataRef as Data?
                    else { continue }
                    let path = String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self)
                    if path == helperPath {
                        helperMayDecryptSilently = true
                    }
                }
            }
            if authorizations.contains(Self.partitionListTag) {
                // The entry's description is a hex-encoded XML plist of partition strings when
                // securityd wrote it, or a plain partition string after some updates rewrite it
                // (a `teamid:`-stamping in-process update stores it undecorated).
                guard let raw = descriptionRef as String? else { return false }
                let decoded = decodedHexString(raw) ?? raw
                guard decoded.contains("apple-tool:") else { return false }
            }
        }
        return helperMayDecryptSilently
    }

    private static func decodedHexString(_ hex: String) -> String? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
