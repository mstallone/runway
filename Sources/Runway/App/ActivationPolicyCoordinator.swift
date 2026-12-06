import AppKit

/// Coordinates the app's process-wide activation policy across foreground surfaces.
///
/// Runway runs as a dockless `.accessory` app, which cannot reliably bring regular windows to the
/// front while another app is active. Foreground surfaces (Settings, Memory, Sparkle update UI)
/// each acquire a named hold to promote the app to `.regular`, returning to `.accessory` only when
/// the last hold releases.
@MainActor
final class ActivationPolicyCoordinator {
    /// The surfaces that can hold a foreground promotion. Holds are per-surface (a set, not a
    /// counter): Sparkle re-asserts the front before every UI stage, so one session may acquire
    /// several times against a single release.
    enum Holder: String {
        case settingsWindow
        case memoryWindow
        case updaterUI
    }

    /// The one coordinator the real app uses — holds only coordinate when every surface talks to
    /// the same instance.
    static let shared = ActivationPolicyCoordinator()

    private var holders: Set<Holder> = []
    private let activationPolicy: @MainActor () -> NSApplication.ActivationPolicy
    private let setActivationPolicy: @MainActor (NSApplication.ActivationPolicy) -> Bool
    private let activate: @MainActor (Bool) -> Void

    convenience init(application: NSApplication = .shared) {
        self.init(
            activationPolicy: { application.activationPolicy() },
            setActivationPolicy: { application.setActivationPolicy($0) },
            activate: { application.activate(ignoringOtherApps: $0) }
        )
    }

    init(
        activationPolicy: @escaping @MainActor () -> NSApplication.ActivationPolicy,
        setActivationPolicy: @escaping @MainActor (NSApplication.ActivationPolicy) -> Bool,
        activate: @escaping @MainActor (Bool) -> Void
    ) {
        self.activationPolicy = activationPolicy
        self.setActivationPolicy = setActivationPolicy
        self.activate = activate
    }

    /// Promotes the app to `.regular` (a Dock icon shows while any hold is live) and activates it,
    /// recording the hold. Re-acquiring an already-held surface just re-asserts the front.
    func acquire(_ holder: Holder, reason: String) {
        holders.insert(holder)
        let before = activationPolicy()
        let accepted = setActivationPolicy(.regular)
        // Continue presenting even if policy promotion is refused; log the refusal loudly.
        activate(true)
        let transition = "policy=\(before.rawValue)->\(activationPolicy().rawValue), holds=\(holders.count)"
        if accepted {
            AppLog.info(.lifecycle, "foreground acquire (\(holder.rawValue): \(reason), \(transition))")
        } else {
            AppLog.warn(
                .lifecycle,
                "foreground acquire (\(holder.rawValue): \(reason), \(transition)) — " +
                    "setActivationPolicy(.regular) refused; window may open behind the frontmost app"
            )
        }
    }

    /// Releases the surface's hold, returning to `.accessory` only when no other surface holds the
    /// front. Never re-activates another window.
    func release(_ holder: Holder) {
        holders.remove(holder)
        guard holders.isEmpty else {
            let remaining = holders.map(\.rawValue).sorted().joined(separator: ", ")
            AppLog.info(.lifecycle, "foreground release (\(holder.rawValue)); still held by \(remaining)")
            return
        }
        if setActivationPolicy(.accessory) {
            AppLog.info(.lifecycle, "foreground release (\(holder.rawValue)); back to accessory")
        } else {
            AppLog.warn(
                .lifecycle,
                "foreground release (\(holder.rawValue)); setActivationPolicy(.accessory) refused — " +
                    "Dock icon may linger until the next policy transition"
            )
        }
    }
}
