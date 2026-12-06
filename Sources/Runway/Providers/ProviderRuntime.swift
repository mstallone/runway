import Foundation

/// Refresh context flags. Kept separate because `runway --force` and automated retries bypass
/// caches unattended and must not raise Keychain UI, while a GUI refresh is user-attended.
enum ProviderRefreshContext {
    /// User-attended refresh from the app; allows raising a Keychain approval dialog.
    @TaskLocal static var isManual = false
    /// Cache-bypassing refresh (⌘R, `runway --force`, or automated retry) for skipping negative caches.
    @TaskLocal static var isForced = false
}

/// An AI provider Runway tracks: reads local credentials, queries usage, and maps the result into
/// a `ProviderSnapshot` of `MetricLine` values (see `docs/adding-a-provider.md`).
///
/// Metric kinds: `.progress` (bounded meter with optional `resetsAt`), `.values` (unbounded numbers),
/// `.badge` (status pill), `.chart` (dated trend), `.text` (local API notice; not rendered as a widget).
/// On failure, return `ProviderSnapshot.error(provider:error:)` with a typed provider error.
@MainActor
protocol ProviderRuntime: AnyObject {
    var provider: Provider { get }
    var widgetDescriptors: [WidgetDescriptor] { get }

    func refresh() async -> ProviderSnapshot

    /// Local-only probe (files, keychain, SQLite; no network) for first-run seeding. Mirrors the
    /// credential sources `refresh()` reads and offloads blocking I/O via `loadOffMainActor`.
    func hasLocalCredentials() async -> Bool

    /// Hard ceiling on one `refresh()` before `WidgetDataStore` cuts it off as hung. Override only
    /// when a provider's sequential request budgets legitimately exceed the default.
    var refreshTimeout: TimeInterval { get }

    /// Receives this Mac's launch-cached snapshot when its account stamp matches `identityKey`,
    /// allowing providers with in-memory fallback state to survive a relaunch.
    func adoptLaunchSnapshot(_ snapshot: ProviderSnapshot, producedByIdentityKey identityKey: String)

    /// Account identity observed from local evidence for the snapshot `refresh()` just returned,
    /// read once right after `refresh()`. `nil` falls back to the card's launch identity.
    var snapshotAccountIdentityKey: String? { get }
}

extension ProviderRuntime {
    func adoptLaunchSnapshot(_ snapshot: ProviderSnapshot, producedByIdentityKey identityKey: String) {}
    var snapshotAccountIdentityKey: String? { nil }

    /// 150s default: above Kimi's full OAuth retry budget (~93s plus loading and the usage
    /// request), Cursor's sequential probe (up to ~130s when the usage export runs to its
    /// deadline), and Codex's claim probe (~45s).
    var refreshTimeout: TimeInterval { WidgetDataStore.defaultProviderRefreshTimeout }
}

/// Runs a blocking credential load off the MainActor so Keychain, file, and SQLite reads do not
/// freeze the UI. Forwards cancellation so a watchdog timeout can drop queued Keychain prompts.
func loadOffMainActor<T: Sendable>(_ load: @escaping @Sendable () -> T) async -> T {
    let task = Task.detached(priority: .utility, operation: load)
    return await withTaskCancellationHandler {
        await task.value
    } onCancel: {
        task.cancel()
    }
}

/// Throwing counterpart for blocking credential reads that distinguish absence from access failure.
func loadOffMainActor<T: Sendable>(_ load: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached(priority: .utility, operation: load)
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}
