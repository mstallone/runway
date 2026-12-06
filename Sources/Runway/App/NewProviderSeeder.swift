import Foundation

/// Probes newly shipped providers once on their first launch and enables any with local credentials.
///
/// Marks newly seen IDs as known synchronously before probing so providers without credentials stay
/// off and are never probed again; already-known providers are untouched to preserve user choices.
@MainActor
enum NewProviderSeeder {
    /// Returns the detection task (for tests to await), or `nil` when there is nothing to do — the
    /// common case: no new providers, or a store still in legacy disabled-list mode (where new providers
    /// default to on already, so there is nothing to detect).
    @discardableResult
    static func reconcileIfNeeded(
        providers: [ProviderRuntime],
        enablement: ProviderEnablementStore
    ) -> Task<Void, Never>? {
        guard enablement.enabledIDs != nil else { return nil }

        let currentIDs = Set(providers.map(\.provider.id))
        // If an enabled-list store has no known set yet, baseline it without probing because we
        // cannot distinguish newly added providers from ones the user explicitly turned off.
        guard !enablement.knownIDs.isEmpty else {
            enablement.registerKnownProviders(currentIDs)
            return nil
        }

        let newIDs = enablement.registerKnownProviders(currentIDs)
        guard !newIDs.isEmpty else { return nil }
        AppLog.info(.config, "new providers since last run: \(newIDs.sorted()); probing local credentials")

        return Task {
            // Same concurrent local-only probe as first-run detection and the Reset All reseed.
            let newProviders = providers.filter { newIDs.contains($0.provider.id) }
            let detected = await FirstRunSeeder.detectLocalProviders(newProviders)
            for id in detected.sorted() {
                // The probe takes a moment; if the user already turned the provider on themselves,
                // leave their toggle alone (setEnabled would be a no-op anyway).
                guard !enablement.isEnabled(id) else { continue }
                AppLog.info(.config, "new provider \(id): credentials detected, enabling")
                enablement.setEnabled(true, for: id)
            }
        }
    }
}
