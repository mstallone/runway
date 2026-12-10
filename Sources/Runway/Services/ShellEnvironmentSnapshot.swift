import Foundation
import os

/// Persisted login-shell environment variables used by identity resolution (provider home overrides
/// and OAuth endpoint switches). `ProcessEnvironmentReader` pins these keys to the launch snapshot
/// for the whole session so every reader sees consistent values regardless of when async shell
/// capture completes; changes apply on the next launch.
struct ShellEnvironmentSnapshot: Codable, Equatable, Sendable {
    /// Identity-relevant, non-secret configuration variables. Secrets (API keys, tokens) must never
    /// be added here — the snapshot lives in UserDefaults as plain text.
    static let capturedKeys = [
        "CLAUDE_CONFIG_DIR", "CODEX_HOME", "XDG_CONFIG_HOME", "MUSE_AUTH_PATH",
        "KIMI_CODE_HOME", "KIMI_CODE_BASE_URL",
        "KIMI_CODE_OAUTH_HOST", "KIMI_OAUTH_HOST",
        "USER_TYPE", "USE_LOCAL_OAUTH", "USE_STAGING_OAUTH",
        "CLAUDE_LOCAL_OAUTH_API_BASE", "CLAUDE_CODE_CUSTOM_OAUTH_URL",
    ]

    /// Captured values. Keys absent here were not exported at capture time, so readers treat
    /// absence as "no override".
    var values: [String: String]
    var capturedAt: Date

    /// Values for every captured key as the (warm) login-shell layer reports them, or `nil` when the
    /// capture failed — a real login shell always exports PATH/HOME, so an empty capture means the
    /// spawn or parse failed and its "facts" must not be persisted.
    static func current(
        shellEnvironment: LoginShellEnvironment = .shared,
        capturedAt: Date = Date()
    ) -> ShellEnvironmentSnapshot? {
        guard shellEnvironment.capturedSuccessfully else { return nil }
        var values: [String: String] = [:]
        for key in capturedKeys {
            if let value = shellEnvironment.value(for: key) { values[key] = value }
        }
        return ShellEnvironmentSnapshot(values: values, capturedAt: capturedAt)
    }
}

/// UserDefaults persistence for the snapshot (`runway.shellEnvSnapshot.v1`). A class so the
/// post-launch refresh task can carry it across actors; UserDefaults itself is thread-safe.
final class ShellEnvironmentSnapshotStore: @unchecked Sendable {
    static let storageKey = "runway.shellEnvSnapshot.v1"

    /// Optional CLI-installed snapshot loaded from the app bundle's `UserDefaults` suite so
    /// identity discovery and every provider's `ProcessEnvironmentReader` pin the exact same facts.
    private static let suiteLaunchSnapshot = OSAllocatedUnfairLock<ShellEnvironmentSnapshot??>(initialState: nil)

    /// Snapshot decoded once at process start and frozen for the process lifetime so
    /// `ProcessEnvironmentReader` stays consistent without re-reading UserDefaults; refreshed
    /// snapshots take effect on the next launch.
    static var launchSnapshot: ShellEnvironmentSnapshot? {
        if let configured = suiteLaunchSnapshot.withLock({ $0 }) {
            return configured
        }
        return standardLaunchSnapshot
    }

    private static let standardLaunchSnapshot: ShellEnvironmentSnapshot? =
        ShellEnvironmentSnapshotStore(defaults: .standard).load()

    /// Pins `launchSnapshot` to the snapshot persisted in `defaults` (used by `UsageReader` when
    /// running inside the CLI whose `UserDefaults.standard` differs from the app's suite).
    @discardableResult
    static func pinLaunchSnapshot(from defaults: UserDefaults) -> ShellEnvironmentSnapshot? {
        let loaded = ShellEnvironmentSnapshotStore(defaults: defaults).load()
        suiteLaunchSnapshot.withLock { $0 = .some(loaded) }
        return loaded
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> ShellEnvironmentSnapshot? {
        guard let data = defaults.data(forKey: Self.storageKey) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(ShellEnvironmentSnapshot.self, from: data) else {
            AppLog.warn(.config, "shell-environment snapshot was undecodable; discarding it")
            defaults.removeObject(forKey: Self.storageKey)
            return nil
        }
        return snapshot
    }

    func save(_ snapshot: ShellEnvironmentSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else {
            AppLog.error(.config, "failed to encode shell-environment snapshot; keeping the previous one")
            return
        }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Wait (off-main, bounded by the capture's own subprocess timeout) for the login-shell capture
    /// kicked off by `prewarm()`, then persist a fresh snapshot of its facts. A failed capture
    /// persists nothing — the previous snapshot's facts stay in place. Callers retain the task and
    /// cancel it on teardown.
    func startRefreshTask(shellEnvironment: LoginShellEnvironment = .shared) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in
            guard shellEnvironment.ensureCaptured(),
                  let snapshot = ShellEnvironmentSnapshot.current(shellEnvironment: shellEnvironment)
            else {
                AppLog.warn(.config, "login-shell capture failed; keeping the previous shell-environment snapshot")
                return
            }
            let previous = load()
            save(snapshot)
            if let previous, previous.values != snapshot.values {
                AppLog.info(.config, "shell-environment snapshot changed since the last capture; launch-time readers pick it up next launch")
            }
        }
    }
}
