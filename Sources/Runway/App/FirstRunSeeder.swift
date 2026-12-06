import Foundation

/// Seeds a fresh install's enabled providers so first launch shows only locally installed tools.
///
/// Synchronously enables `fallbackProviderIDs` (Claude, Codex, Cursor), then asynchronously probes
/// every provider's `hasLocalCredentials()` (local-only, no network) and updates the set to the
/// detected providers unless nothing was detected or the user already changed a toggle.
@MainActor
enum FirstRunSeeder {
    /// The established providers (see AGENTS.md "## Providers"), shown when detection finds nothing.
    static let fallbackProviderIDs: Set<String> = ["claude", "codex", "cursor"]

    /// Returns the detection task (for tests to await), or `nil` when no seeding happened. The
    /// `enabledIDs == nil` guard makes seeding idempotent: an already-seeded store (e.g. an unbundled
    /// `swift run`, which always reports fresh) is never overwritten.
    @discardableResult
    static func seedIfNeeded(
        isFreshInstall: Bool,
        providers: [ProviderRuntime],
        enablement: ProviderEnablementStore,
        onboarding: OnboardingStore
    ) -> Task<Void, Never>? {
        guard isFreshInstall, enablement.enabledIDs == nil else { return nil }

        // Baseline the known-provider set: everything shipping today has been "seen" by this install,
        // so `NewProviderSeeder` only ever probes providers added in a later release.
        enablement.registerKnownProviders(Set(providers.map(\.provider.id)))
        onboarding.markCustomizeHintPending()
        return seedFallbackThenDetect(providers: providers, enablement: enablement, logPrefix: "first run")
    }

    /// Re-runs local credential detection for Customize "Reset All", snapping synchronously to the
    /// fallback set and updating to the detected set when the probe finishes (keeping any toggle the
    /// user flips mid-probe, or the fallback if nothing is detected).
    @discardableResult
    static func reseed(
        providers: [ProviderRuntime],
        enablement: ProviderEnablementStore
    ) -> Task<Void, Never> {
        seedFallbackThenDetect(providers: providers, enablement: enablement,
                               logPrefix: "reset all", probeVerb: "re-probing")
    }

    /// Shared seed-probe-update flow for first-run seeding and Reset All. Keeps the fallback if
    /// nothing is detected, and leaves the store alone if the user changed toggles during the probe.
    private static func seedFallbackThenDetect(
        providers: [ProviderRuntime],
        enablement: ProviderEnablementStore,
        logPrefix: String,
        probeVerb: String = "probing"
    ) -> Task<Void, Never> {
        let fallback = fallbackProviderIDs.intersection(Set(providers.map(\.provider.id)))
        enablement.seedEnabledProviders(fallback)
        AppLog.info(.config, "\(logPrefix): seeded providers \(fallback.sorted()); \(probeVerb) local credentials")
        return Task {
            let detected = await detectLocalProviders(providers)
            AppLog.info(.config, "\(logPrefix): detected credentials for \(detected.sorted())")
            guard enablement.enabledIDs == fallback, !detected.isEmpty else { return }
            enablement.seedEnabledProviders(detected)
        }
    }

    /// Probes `hasLocalCredentials()` concurrently across all providers (local files/keychain only,
    /// no network). Running probes in parallel avoids summing per-provider `security`/`sqlite3`
    /// subprocess waits.
    static func detectLocalProviders(_ providers: [ProviderRuntime]) async -> Set<String> {
        let probes = providers.map { provider in
            (provider.provider.id, Task { await provider.hasLocalCredentials() })
        }
        var detected = Set<String>()
        for (id, probe) in probes where await probe.value {
            detected.insert(id)
        }
        return detected
    }
}
