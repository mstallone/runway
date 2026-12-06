import Foundation
import Observation

/// Source of truth for which providers are enabled.
///
/// Storage keys:
/// - `runway.enabledProviders.v1`: active enabled-list mode; takes precedence when present.
/// - `runway.disabledProviders.v1`: legacy disabled-list fallback kept for downgrade compatibility.
/// - `runway.knownProviders.v1`: providers this install has seen, so `NewProviderSeeder` probes
///   only newly shipped providers without re-enabling ones the user turned off.
@MainActor
@Observable
final class ProviderEnablementStore {
    private static let disabledStorageKey = "runway.disabledProviders.v1"
    private static let enabledStorageKey = "runway.enabledProviders.v1"
    private static let knownStorageKey = "runway.knownProviders.v1"

    /// Posted when the enabled provider set changes so the refresh loop wakes promptly without
    /// observing noisy `UserDefaults.didChangeNotification` traffic.
    nonisolated static let didChangeNotification = Notification.Name("ProviderEnablementDidChange")

    /// Called when a provider transitions from disabled to enabled (wired to clear failure backoff).
    var onProviderEnabled: (@MainActor (String) -> Void)?
    /// Called after any enablement change (for example to rewrite the synced iCloud document).
    var onChange: (@MainActor () -> Void)?

    /// Disabled provider IDs in legacy disabled-list mode; empty when `enabledIDs` is active.
    private(set) var disabledIDs: Set<String>
    /// Enabled provider IDs; `nil` indicates legacy disabled-list mode.
    private(set) var enabledIDs: Set<String>?
    /// Provider IDs this install has seen.
    private(set) var knownIDs: Set<String>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let enabled = defaults.stringArray(forKey: Self.enabledStorageKey) {
            self.enabledIDs = Set(enabled)
            self.disabledIDs = []
        } else {
            self.enabledIDs = nil
            self.disabledIDs = Set(defaults.stringArray(forKey: Self.disabledStorageKey) ?? [])
        }
        self.knownIDs = Set(defaults.stringArray(forKey: Self.knownStorageKey) ?? [])
    }

    func isEnabled(_ id: String) -> Bool {
        if let enabledIDs { return enabledIDs.contains(id) }
        return !disabledIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        if var ids = enabledIDs {
            if enabled { ids.insert(id) } else { ids.remove(id) }
            // A no-op toggle (re-setting the same value) shouldn't persist or wake the refresh loop.
            guard ids != enabledIDs else { return }
            enabledIDs = ids
            defaults.set(Array(ids), forKey: Self.enabledStorageKey)
        } else {
            let before = disabledIDs
            if enabled {
                disabledIDs.remove(id)
            } else {
                disabledIDs.insert(id)
            }
            guard disabledIDs != before else { return }
            defaults.set(Array(disabledIDs), forKey: Self.disabledStorageKey)
        }
        // Clear failure backoff before posting the wake notification so the triggered refresh runs.
        if enabled { onProviderEnabled?(id) }
        onChange?()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// Records `ids` as seen and returns the subset that was new.
    @discardableResult
    func registerKnownProviders(_ ids: Set<String>) -> Set<String> {
        let new = ids.subtracting(knownIDs)
        guard !new.isEmpty else { return [] }
        knownIDs.formUnion(new)
        defaults.set(Array(knownIDs), forKey: Self.knownStorageKey)
        return new
    }

    /// Switches the store into enabled-list mode with `ids`, firing `onProviderEnabled` and
    /// `didChangeNotification` when the set changes.
    func seedEnabledProviders(_ ids: Set<String>) {
        let newlyEnabled = ids.filter { !isEnabled($0) }
        let changed = enabledIDs != ids
        enabledIDs = ids
        disabledIDs = []
        defaults.set(Array(ids), forKey: Self.enabledStorageKey)
        guard changed else { return }
        for id in newlyEnabled.sorted() { onProviderEnabled?(id) }
        onChange?()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}
