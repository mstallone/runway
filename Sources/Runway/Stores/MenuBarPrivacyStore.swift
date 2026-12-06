import Foundation
import Observation

/// Screen-share privacy mode: persists the setting and tracks live capture state while enabled.
/// Combines window-server notifications with a short fallback poll; does no work when disabled.
@MainActor
@Observable
final class MenuBarPrivacyStore {
    static let key = "hideUsageWhileScreenSharing"

    /// How often the poll re-checks the watcher flag while the setting is on. Short enough that a
    /// missed notification exposes usage for a few seconds at worst; the check itself is a single
    /// cheap window-server call.
    static let pollInterval: Duration = .seconds(3)

    /// The persisted preference (default off). Stored here rather than as a view-local `@AppStorage`
    /// so the AppKit strip renderer honors exactly the value the Settings toggle writes. Toggling it
    /// starts/stops the capture monitoring, so the off state costs nothing.
    var hideUsageWhileScreenSharing: Bool {
        didSet {
            guard hideUsageWhileScreenSharing != oldValue else { return }
            defaults.set(hideUsageWhileScreenSharing, forKey: Self.key)
            if hideUsageWhileScreenSharing {
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }
    }

    /// Whether a screen capture is active right now. Only maintained while the setting is on;
    /// always `false` otherwise.
    private(set) var screenIsCaptured = false

    /// True exactly when the menu bar should show the wordmark instead of usage values.
    var concealUsage: Bool { hideUsageWhileScreenSharing && screenIsCaptured }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let probe: @MainActor () -> Bool
    @ObservationIgnored private let installChangeNotifications: @MainActor (@escaping @Sendable () -> Void) -> Void
    @ObservationIgnored private let userPresence: UserPresenceMonitor?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    /// The probe and notification installer default to the real window-server signal
    /// (`ScreenCaptureProbe`) and are injectable so tests can pin the capture state deterministically.
    init(
        defaults: UserDefaults = .standard,
        userPresence: UserPresenceMonitor? = nil,
        probe: @escaping @MainActor () -> Bool = ScreenCaptureProbe.isScreenCaptured,
        installChangeNotifications: @escaping @MainActor (@escaping @Sendable () -> Void) -> Void = ScreenCaptureProbe.installChangeNotifications
    ) {
        self.defaults = defaults
        self.userPresence = userPresence
        self.probe = probe
        self.installChangeNotifications = installChangeNotifications
        self.hideUsageWhileScreenSharing = defaults.bool(forKey: Self.key)
        // `didSet` doesn't fire during init; arm monitoring for a persisted-on launch directly.
        if hideUsageWhileScreenSharing {
            startMonitoring()
        }
    }

    deinit { pollTask?.cancel() }

    /// Re-reads the watcher flag and publishes a change. Called by the poll, the window-server
    /// notification hop, and monitoring start. Reads through the setting so a stale notification
    /// arriving after the toggle turned off can't re-conceal.
    func refreshCaptureState() {
        let captured = hideUsageWhileScreenSharing && probe()
        guard captured != screenIsCaptured else { return }
        screenIsCaptured = captured
        AppLog.info(.menubar, captured
            ? "Screen capture detected; menu bar shows the wordmark"
            : "Screen capture ended; menu bar shows usage again")
    }

    private func startMonitoring() {
        guard pollTask == nil else { return }
        installChangeNotifications { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshCaptureState()
            }
        }
        refreshCaptureState()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                if let presence = self?.userPresence {
                    await presence.waitUntilActive()
                    guard !Task.isCancelled else { return }
                    self?.refreshCaptureState()
                }
                try? await Task.sleep(for: Self.pollInterval, tolerance: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.refreshCaptureState()
            }
        }
    }

    private func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
        if screenIsCaptured {
            screenIsCaptured = false
        }
    }
}
