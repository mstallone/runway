import AppKit
import Observation

/// Renders the pinned-metrics menu-bar strip and re-renders whenever observed inputs change.
///
/// Re-arms one-shot `withObservationTracking` on every render and debounces updates briefly (50ms)
/// so bursts of snapshot writes coalesce into a single AppKit update.
@MainActor
final class StatusItemImageUpdater {
    private let render: () -> MenuBarStripPresentation
    private let debounce: Duration
    private let gate: StatusItemPresentationGate
    private var observationGeneration: UInt64 = 0
    private var pendingUpdateTask: Task<Void, Never>?

    /// - Parameter apply: sets the rendered image and native tooltip regions onto the status item.
    ///   Returns `false` when the status button wasn't available, so the presentation is re-sent on
    ///   the next update instead of being remembered as applied.
    convenience init(container: AppContainer, apply: @escaping (MenuBarStripPresentation) -> Bool) {
        self.init(
            render: { Self.renderButtonPresentation(for: container) },
            debounce: .milliseconds(50),
            apply: apply
        )
    }

    init(
        render: @escaping () -> MenuBarStripPresentation,
        debounce: Duration = .milliseconds(50),
        apply: @escaping (MenuBarStripPresentation) -> Bool
    ) {
        self.render = render
        self.debounce = debounce
        self.gate = StatusItemPresentationGate(apply: apply)
    }

    /// Render now and re-arm on the next observable change.
    func update() {
        pendingUpdateTask?.cancel()
        pendingUpdateTask = nil
        observationGeneration &+= 1
        let generation = observationGeneration
        let presentation = withObservationTracking {
            render()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDelayedUpdate(for: generation)
            }
        }
        gate.submit(presentation)
    }

    /// Re-applies even an unchanged presentation on the next `update()` — for when AppKit rebuilds
    /// the status button (the notch rescue's autosave bounce) and the applied image is gone.
    func forceNextApply() {
        gate.invalidate()
    }

    /// The observation callback fires only once until `update()` reads and re-arms it. Waiting here lets
    /// any immediately-following writes land first; the eventual render then reads their latest values.
    private func scheduleDelayedUpdate(for generation: UInt64) {
        guard generation == observationGeneration, pendingUpdateTask == nil else { return }
        let debounce = self.debounce
        pendingUpdateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: debounce)
            guard let self, !Task.isCancelled, generation == self.observationGeneration else { return }
            self.pendingUpdateTask = nil
            self.update()
        }
    }

    /// The pinned-metrics strip in the chosen style, or the app icon when nothing is pinned.
    private static func renderButtonPresentation(for container: AppContainer) -> MenuBarStripPresentation {
        // Screen-share privacy: while a capture is active (and the setting is on), the strip is
        // replaced with the wordmark so a shared screen never carries usage numbers. Read inside the
        // observation closure so the render re-arms on capture-state changes too.
        if container.privacy.concealUsage {
            let image = MenuBarStripRenderer.privacyImage
                ?? MenuBarIcon.image
                ?? MenuBarStripRenderer.fallbackIcon
            return MenuBarStripPresentation(image: image, toolTipRegions: [])
        }
        let content = MenuBarContentBuilder.build(
            groups: container.layout.pinnedGroups,
            data: { container.dataStore.data(for: $0) },
            title: { container.displayName(for: $0) },
            quotaDescriptors: { container.registry.descriptors(for: $0).filter(container.dataStore.isMetricApplicable) },
            loginRequired: container.dataStore.loginRequired(for:)
        )
        if let presentation = MenuBarStripRenderer.presentation(
            for: content,
            style: container.layout.menuBarStyle
        ) {
            return presentation
        }
        let image = MenuBarIcon.image ?? MenuBarStripRenderer.fallbackIcon
        return MenuBarStripPresentation(image: image, toolTipRegions: [])
    }
}

/// Forwards a presentation to AppKit only when it differs from the last applied one, avoiding
/// redundant button layout and tooltip re-registration. Compares images by object identity because
/// `MenuBarStripRenderer` memoizes unchanged renders and privacy/fallback images are singletons.
@MainActor
final class StatusItemPresentationGate {
    private let apply: (MenuBarStripPresentation) -> Bool
    private var lastApplied: MenuBarStripPresentation?

    init(apply: @escaping (MenuBarStripPresentation) -> Bool) {
        self.apply = apply
    }

    func submit(_ presentation: MenuBarStripPresentation) {
        if let lastApplied,
           lastApplied.image === presentation.image,
           lastApplied.toolTipRegions == presentation.toolTipRegions {
            return
        }
        if apply(presentation) {
            lastApplied = presentation
        }
    }

    /// Forgets the applied state so the next `submit` re-applies even an unchanged presentation.
    func invalidate() {
        lastApplied = nil
    }
}
