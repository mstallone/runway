import Foundation

protocol ICloudDeviceIDStoring: Sendable {
    func readDeviceID() throws -> String?
    func writeDeviceID(_ deviceID: String) throws
    /// Recovers the device ID from a legacy login-keychain item and writes it to the current store,
    /// returning `nil` if none exists. Called only when both the current store and saved preference
    /// are empty; `allowInteraction` is `true` only for explicit user recovery.
    func migrateLegacyDeviceID(allowInteraction: Bool) throws -> String?
}

struct KeychainICloudDeviceIDStore: ICloudDeviceIDStoring {
    private let service: String
    private let legacyOwnedService: String
    private let legacyService: String
    private let ownedStore: any RunwayOwnedSecretStoring
    private let legacyKeychain: any KeychainReading

    init(
        ownedStore: any RunwayOwnedSecretStoring = RunwayOwnedFileStore(),
        legacyKeychain: any KeychainReading = SecurityKeychainAccessor(),
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.mattstallone.runway"
    ) {
        self.ownedStore = ownedStore
        self.legacyKeychain = legacyKeychain
        self.service = "\(bundleIdentifier).icloud-sync-device-id.v3"
        self.legacyOwnedService = "\(bundleIdentifier).icloud-sync-device-id.v2"
        self.legacyService = "\(bundleIdentifier).icloud-sync-device-id.v1"
    }

    func readDeviceID() throws -> String? {
        try ownedStore.read(service: service)
    }

    func writeDeviceID(_ deviceID: String) throws {
        try ownedStore.write(service: service, value: deviceID)
    }

    /// One-time recovery from legacy login-keychain items (`v2` owned by Runway, `v1` via
    /// `/usr/bin/security`) when both the current private file and saved preference are absent.
    /// Automatic calls stay non-interactive; interactive recovery runs only from Restore Sync Access.
    /// Legacy items are left untouched once copied.
    func migrateLegacyDeviceID(allowInteraction: Bool) throws -> String? {
        if allowInteraction {
            // Bypass the existence probe so a breaker tripped by an earlier non-interactive read
            // does not block explicit user recovery.
            if let legacy = try legacyKeychain.readGenericPasswordAllowingUserInteraction(
                service: legacyOwnedService,
                account: "runway"
            ) {
                try ownedStore.write(service: service, value: legacy)
                return legacy
            }
            guard let legacy = try legacyKeychain
                .readGenericPasswordForCurrentUserAllowingUserInteraction(service: legacyService)
            else { return nil }
            try ownedStore.write(service: service, value: legacy)
            return legacy
        }

        // Prefer the newer v2 item. Its account is fixed and distinct from the current-user account
        // used by v1, so each query joins the coordinator flight for the exact item it represents.
        switch legacyKeychain.genericPasswordExists(service: legacyOwnedService, account: "runway") {
        case false:
            break
        case nil:
            throw KeychainError.readFailed("Couldn’t check Keychain for this Mac’s iCloud Sync ID.")
        case true?:
            switch legacyKeychain.readGenericPasswordWithoutUserInteraction(
                service: legacyOwnedService,
                account: "runway"
            ) {
            case .value(let legacy):
                try ownedStore.write(service: service, value: legacy)
                return legacy
            case .missing:
                break
            case .unavailable:
                throw KeychainError.readFailed(
                    "Approve Keychain access to keep this Mac’s iCloud Sync linked. Click Restore Sync Access in Settings."
                )
            }
        }

        // Tri-state: `false` confirms a fresh install; `nil` means the probe could not answer, so
        // fail instead of minting a duplicate device ID.
        switch legacyKeychain.genericPasswordForCurrentUserExists(service: legacyService) {
        case false:
            return nil
        case nil:
            throw KeychainError.readFailed("Couldn’t check Keychain for this Mac’s iCloud Sync ID.")
        case true?:
            break
        }
        // Launch and retry paths may reuse a value already approved in this process, but never
        // request the legacy secret themselves. The Settings recovery button is the explicit
        // user action that can seed this cache and complete the one-time migration.
        let legacy: String
        switch legacyKeychain.readGenericPasswordForCurrentUserWithoutUserInteraction(service: legacyService) {
        case .value(let value):
            legacy = value
        case .missing:
            return nil
        case .unavailable:
            throw KeychainError.readFailed(
                "Approve Keychain access to keep this Mac’s iCloud Sync linked. Click Restore Sync Access in Settings."
            )
        }
        try ownedStore.write(service: service, value: legacy)
        return legacy
    }
}
