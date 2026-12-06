import AppKit

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private var container: AppContainer?
    private var singleInstanceLock: SingleInstanceLock.Token?
    private let updater = UpdaterController()
    private var launchTask: Task<Void, Never>?

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Open/trim the file log, seed the cached level, and emit the startup line before anything
        // else logs so early session lines are captured.
        AppLog.bootstrap()
        URLCache.shared.removeAllCachedResponses()
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
        // Kernel-level single-instance lock: rejects duplicates even when two copies launch too
        // close together for LaunchServices to see the peer.
        var holdsLock = false
        if let bundleID = Bundle.main.bundleIdentifier {
            switch SingleInstanceLock.acquire(bundleIdentifier: bundleID) {
            case .acquired(let token):
                singleInstanceLock = token
                holdsLock = true
            case .alreadyRunning:
                SingleInstanceGuard.activateExistingInstance()
                AppLog.info(.lifecycle, "duplicate launch detected by process lock; terminating")
                NSApp.terminate(nil)
                return
            case .failed(let message):
                AppLog.error(.lifecycle, "single-instance lock unavailable: \(message)")
            }
        }
        // Do not consult the workspace guard after winning the lock: its snapshot can still include
        // a mid-exit lock loser with a lower PID, and yielding to it would leave zero running
        // instances. The guard is only a fallback for unbundled launches or lock failure.
        // `NSApp.terminate(_:)` unwinds asynchronously and is cancellable, so return immediately.
        if !holdsLock, SingleInstanceGuard.deferToExistingInstance() {
            AppLog.info(.lifecycle, "duplicate launch detected; handing off to the running instance and terminating")
            NSApp.terminate(nil)
            return
        }
        // Run versioned settings migration before anything reads or writes UserDefaults so stores
        // see migrated values and a fresh install still presents an empty domain. Record the
        // resumable first-run seed marker before `migrate()` stamps the schema version.
        let shouldSeedFirstRun = SettingsMigrator.prepareFirstRunSeed()
        SettingsMigrator.migrate()
        // Let only the `SMAppService` login item drive startup: opt out of AppKit's reopen-on-login
        // so a reboot doesn't also restore us and race the login item in the first place. The lock
        // above resolves same-bundle startup races even if both launch triggers fire; this just avoids
        // the wasted second launch.
        NSApp.disableRelaunchOnLogin()
        // App-wide theme override (NSApp.appearance): the popover ignores SwiftUI's
        // preferredColorScheme, so the override is applied at the AppKit level once at launch;
        // the Theme picker on the Settings screen re-applies it on change.
        AppearanceSetting.applyCurrent()
        launchTask = Task { [weak self] in
            guard let self else { return }
            let container = await AppContainer(shouldSeedFirstRun: shouldSeedFirstRun)
            guard !Task.isCancelled else { return }
            self.container = container
            self.statusItemController = StatusItemController(container: container, updater: self.updater)
            // Starts background update checks (release build only; dormant under preview/`swift run`).
            self.updater.start()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--preview-reset-notification") {
                await AppNotifications.shared.previewResetExpiryNotification()
            }
            #endif
        }
    }

    /// Quit bypasses every window's `windowShouldClose`, so a dirty Memory editor gets its
    /// Save / Discard / Cancel say here before the process exits.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MemoryWindowController.terminationReplyForDirtyEditor()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        launchTask?.cancel()
        // A quit mid-refresh must not drop completed providers' snapshot-cache writes: batch passes
        // coalesce persistence, so flush whatever is pending before the process goes away.
        container?.dataStore.flushPendingSnapshotWork()
        // File-log appends run on a background queue; drain them so the log's tail survives a quit.
        AppLog.flushFileSink()
    }
}
