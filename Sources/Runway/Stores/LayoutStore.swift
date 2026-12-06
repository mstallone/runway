import SwiftUI
import Observation

/// Mutable layout: which widgets are enabled, provider order, and each provider's metric order.
/// `placed` is the enabled set (with stable widget ids); `metricOrderByProvider` is the user's custom order.
@MainActor
@Observable
final class LayoutStore {
    // Swift's private access is file-scoped. Members shared with `LayoutStore+Customization.swift`
    // stay module-internal below; implementation details used only here remain private.
    var placed: [PlacedWidget]

    /// In-popover navigation state; forwarded through the `screen`, `customizeProviderID`,
    /// and `screenSlide*` properties below.
    private let navigation = PopoverNavigationStore()

    var screen: PopoverScreen {
        get { navigation.screen }
        set { navigation.screen = newValue }
    }
    var screenSlideFrom: PopoverScreen { navigation.screenSlideFrom }
    var screenSlideID: Int { navigation.screenSlideID }
    var customizeProviderID: String? {
        get { navigation.customizeProviderID }
        set { navigation.customizeProviderID = newValue }
    }
    /// Persisted provider display order for both the dashboard and Customize.
    var providerOrder: [String]
    /// Persisted metric order per provider; toggling a metric on or off preserves its slot.
    var metricOrderByProvider: [String: [String]]

    /// Pinned descriptor IDs (membership only; display order follows provider and metric order).
    /// Capped via `canPin` to `maxPinsPerProvider` applicable pins per provider; dormant pins for
    /// other account types stay persisted.
    private(set) var pinnedMetricIDs: Set<String>

    /// Descriptor IDs hidden behind the per-provider expand caret (membership only; order follows
    /// `metricOrderByProvider`, and membership persists while a metric is disabled).
    var expandedMetricIDs: Set<String>

    /// Provider IDs currently expanded in the open popover (transient; cleared on close).
    private(set) var expandedProviderIDs: Set<String>

    private let pinNotice = TransientNotice<String?>(clearedValue: nil, timeout: .seconds(3))
    private let shareNotice = TransientNotice<Bool>(clearedValue: false, timeout: .seconds(2.5))
    private let customizeNotice = TransientNotice<CustomizationNoticeContent?>(clearedValue: nil, timeout: .seconds(2.5))

    /// Transient message shown in the footer after a denied pin attempt.
    var pinLimitNotice: String? { pinNotice.value }
    var pinNoticeShakeTrigger: Int { pinNotice.trigger }

    /// Transient "Copied to clipboard" confirmation pill.
    var shareConfirmation: Bool { shareNotice.value }
    var shareConfirmationTrigger: Int { shareNotice.trigger }

    /// Transient Customize confirmation or denial pill.
    var customizationNotice: String? { customizeNotice.value?.message }
    var customizationNoticeTone: CustomizationNoticeTone { customizeNotice.value?.tone ?? .positive }
    var customizationNoticeTrigger: Int { customizeNotice.trigger }

    /// Session-scoped undo stack of pre-change `LayoutSnapshot`s.
    private var undoHistory = LayoutUndoHistory()
    /// Prevents nested mutations and undo replay from recording duplicate steps.
    private var isApplyingUndo = false

    /// Menu-bar display style (Text strip vs. compact Bars). Persisted; defaults to `.text`.
    var menuBarStyle: MenuBarStyle {
        didSet { persistence.saveMenuBarStyle(menuBarStyle) }
    }

    let registry: WidgetRegistry
    private let persistence: LayoutPersistence
    private let defaultMetricIDs: [String]
    private let defaultPinnedMetricIDs: [String]
    private let defaultExpandedMetricIDs: [String]
    var defaultExpandedOnEnableIDs: Set<String>
    let isProviderEnabled: @MainActor (String) -> Bool

    init(
        registry: WidgetRegistry,
        defaults: UserDefaults = .standard,
        storageKey: String = "runway.layout.v1",
        defaultMetricIDs: [String] = DefaultLayout.metricIDs,
        migrationBaselineMetricIDs: [String] = DefaultLayout.migrationBaselineMetricIDs,
        defaultPinnedMetricIDs: [String] = DefaultLayout.pinnedMetricIDs,
        defaultExpandedMetricIDs: [String] = DefaultLayout.expandedMetricIDs,
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true }
    ) {
        self.registry = registry
        let persistence = LayoutPersistence(defaults: defaults, storageKey: storageKey)
        self.persistence = persistence
        // Extra account cards seed their family's defaults; the migration baseline stays untranslated.
        let registryProviderIDs = registry.providers.map(\.id)
        let translatedMetricIDs = DefaultLayout.translatedForAccountCards(defaultMetricIDs, providerIDs: registryProviderIDs)
        let translatedPinnedIDs = DefaultLayout.translatedForAccountCards(
            defaultPinnedMetricIDs,
            providerIDs: registryProviderIDs
        )
        let translatedExpandedIDs = DefaultLayout.translatedForAccountCards(defaultExpandedMetricIDs, providerIDs: registryProviderIDs)
        self.defaultMetricIDs = translatedMetricIDs
        self.defaultPinnedMetricIDs = translatedPinnedIDs
        self.defaultExpandedMetricIDs = translatedExpandedIDs
        self.isProviderEnabled = isProviderEnabled

        let initial = LayoutBootstrap.load(
            registry: registry,
            persistence: persistence,
            defaults: LayoutDefaultSet(
                metricIDs: translatedMetricIDs,
                migrationBaselineMetricIDs: migrationBaselineMetricIDs,
                pinnedMetricIDs: translatedPinnedIDs,
                expandedMetricIDs: translatedExpandedIDs
            )
        )
        placed = initial.placed
        providerOrder = initial.providerOrder
        metricOrderByProvider = initial.metricOrderByProvider
        pinnedMetricIDs = initial.pinnedMetricIDs
        expandedMetricIDs = initial.expandedMetricIDs
        expandedProviderIDs = []
        defaultExpandedOnEnableIDs = initial.defaultExpandedOnEnableIDs
        menuBarStyle = initial.menuBarStyle

        if initial.shouldPersistExpandOnEnable { persistExpandOnEnable() }
        if initial.shouldPersistPins { persistPins() }
        if initial.shouldPersistExpanded { persistExpanded() }
        if let seededDefaults = initial.seededDefaultsToPersist { persistSeededDefaults(seededDefaults) }
        syncPlacedOrder(persistChanges: initial.shouldPersistPlaced)
    }

    func isProviderExpanded(_ providerID: String) -> Bool {
        registry.provider(id: providerID) != nil && expandedProviderIDs.contains(providerID)
    }

    @discardableResult
    func setProviderExpanded(_ expanded: Bool, for providerID: String) -> Bool {
        guard registry.provider(id: providerID) != nil else { return false }
        guard expandedProviderIDs.contains(providerID) != expanded else { return false }
        if expanded {
            expandedProviderIDs.insert(providerID)
        } else {
            expandedProviderIDs.remove(providerID)
        }
        return true
    }

    /// Collapses all expanded provider cards when the popover closes.
    @discardableResult
    func collapseExpandedProviders() -> Bool {
        guard !expandedProviderIDs.isEmpty else { return false }
        expandedProviderIDs.removeAll()
        return true
    }

    // MARK: - Customize mutations

    func setMetricEnabled(_ descriptorID: String, _ enabled: Bool) {
        recordingUndoStep {
            if enabled {
                if defaultExpandedOnEnableIDs.remove(descriptorID) != nil {
                    expandedMetricIDs.insert(descriptorID)
                    persistExpanded()
                    persistExpandOnEnable()
                }
                add(descriptorID)
            } else if let widget = placed.first(where: { $0.descriptorID == descriptorID }) {
                remove(widget.id)
            }
        }
    }

    // MARK: - Undo

    var canUndo: Bool { undoHistory.canUndo }

    private func currentSnapshot() -> LayoutSnapshot {
        LayoutSnapshot(
            placed: placed,
            providerOrder: providerOrder,
            metricOrderByProvider: metricOrderByProvider,
            pinnedMetricIDs: pinnedMetricIDs,
            expandedMetricIDs: expandedMetricIDs,
            defaultExpandedOnEnableIDs: defaultExpandedOnEnableIDs
        )
    }

    /// Runs a layout mutation and pushes a pre-change undo snapshot if the state actually changed.
    /// Nested calls and undo replay coalesce via `isApplyingUndo`.
    func recordingUndoStep<T>(_ body: () -> T) -> T {
        guard !isApplyingUndo else { return body() }
        let before = currentSnapshot()
        isApplyingUndo = true
        defer { isApplyingUndo = false }
        let result = body()
        if currentSnapshot() != before {
            undoHistory.record(before)
        }
        return result
    }

    /// Restores the most recent undo snapshot, returning `false` when the stack is empty.
    @discardableResult
    func undo() -> Bool {
        guard let snapshot = undoHistory.popLast() else { return false }
        isApplyingUndo = true
        defer { isApplyingUndo = false }
        restore(snapshot)
        return true
    }

    /// Restores undoable layout fields and persists them (`expandedProviderIDs` is transient UI state).
    private func restore(_ snapshot: LayoutSnapshot) {
        placed = snapshot.placed
        providerOrder = snapshot.providerOrder
        metricOrderByProvider = snapshot.metricOrderByProvider
        pinnedMetricIDs = snapshot.pinnedMetricIDs
        expandedMetricIDs = snapshot.expandedMetricIDs
        defaultExpandedOnEnableIDs = snapshot.defaultExpandedOnEnableIDs
        persist()
        persistProviderOrder()
        persistMetricOrder()
        persistPins()
        persistExpanded()
        persistExpandOnEnable()
    }

    // MARK: - Menu bar pins

    /// Text-strip columns stack at most two values per provider.
    static let maxPinsPerProvider = 2

    func isPinned(_ descriptorID: String) -> Bool {
        registry.descriptor(id: descriptorID) != nil && pinnedMetricIDs.contains(descriptorID)
    }

    /// Count only pins that can render for the current account. Dormant pins remain persisted so an
    /// account/plan change can restore them, but they must not consume one of the current account's
    /// two usable menu-bar slots.
    func pinnedCount(
        forProvider providerID: String,
        matching isApplicable: (WidgetDescriptor) -> Bool
    ) -> Int {
        pinnedMetricIDs.count { descriptorID in
            guard let descriptor = registry.descriptor(id: descriptorID) else { return false }
            return descriptor.providerID == providerID && isApplicable(descriptor)
        }
    }

    /// Whether `descriptorID` can be newly pinned without breaking a cap. Already-pinned ids return
    /// `true`, so the toggle stays active for unpinning.
    func canPin(
        _ descriptorID: String,
        matching isApplicable: (WidgetDescriptor) -> Bool
    ) -> Bool {
        if pinnedMetricIDs.contains(descriptorID) { return true }
        guard let descriptor = registry.descriptor(id: descriptorID),
              descriptor.pinnable,
              isApplicable(descriptor)
        else { return false }
        if pinnedCount(forProvider: descriptor.providerID, matching: isApplicable) >= Self.maxPinsPerProvider {
            return false
        }
        return true
    }

    /// Why `descriptorID` can't be pinned right now, or `nil` when it can. The single source for the
    /// pin button's tooltip and the denied-click feedback, so both always state the same rule.
    func pinDenialReason(
        _ descriptorID: String,
        matching isApplicable: (WidgetDescriptor) -> Bool
    ) -> String? {
        guard !canPin(descriptorID, matching: isApplicable) else { return nil }
        if let providerID = registry.descriptor(id: descriptorID)?.providerID,
           pinnedCount(forProvider: providerID, matching: isApplicable) >= Self.maxPinsPerProvider {
            return "Up to \(Self.maxPinsPerProvider) stars per provider"
        }
        return nil
    }

    /// Record a denied pin attempt so the footer can explain the cap (shown for a few seconds,
    /// with a deny shake on every attempt).
    func notePinDenied(
        _ descriptorID: String,
        matching isApplicable: (WidgetDescriptor) -> Bool
    ) {
        guard let reason = pinDenialReason(descriptorID, matching: isApplicable) else { return }
        pinNotice.present(reason)
    }

    /// Clears the pin-limit notice immediately (called on popover close).
    func clearPinLimitNotice() {
        pinNotice.clear()
    }

    func presentShareConfirmation() {
        shareNotice.present(true)
    }

    /// Clears the share confirmation immediately (called on popover close).
    func clearShareConfirmation() {
        shareNotice.clear()
    }

    func presentCustomizationNotice(_ message: String, tone: CustomizationNoticeTone = .positive) {
        customizeNotice.present(CustomizationNoticeContent(message: message, tone: tone))
    }

    /// Clears the Customize notice immediately (called on popover close).
    func clearCustomizationNotice() {
        customizeNotice.clear()
    }

    /// Pins or unpins a metric, enforcing `canPin` for the current applicability predicate.
    func setPinned(_ pinned: Bool, for descriptorID: String) {
        setPinned(pinned, for: descriptorID, matching: { _ in true })
    }

    func setPinned(
        _ pinned: Bool,
        for descriptorID: String,
        matching isApplicable: (WidgetDescriptor) -> Bool
    ) {
        recordingUndoStep {
            if pinned {
                guard canPin(descriptorID, matching: isApplicable),
                      registry.descriptor(id: descriptorID) != nil
                else { return }
                guard pinnedMetricIDs.insert(descriptorID).inserted else { return }
            } else {
                guard pinnedMetricIDs.remove(descriptorID) != nil else { return }
            }
            persistPins()
        }
    }

    func togglePin(
        _ descriptorID: String,
        matching isApplicable: (WidgetDescriptor) -> Bool
    ) {
        setPinned(!isPinned(descriptorID), for: descriptorID, matching: isApplicable)
    }

    func persistPins() {
        persistence.savePins(pinnedMetricIDs)
    }

    func persistExpanded() {
        persistence.saveExpandedMetrics(expandedMetricIDs)
    }

    func persistExpandOnEnable() {
        persistence.saveExpandOnEnable(defaultExpandedOnEnableIDs)
    }

    // MARK: - Mutations

    func add(_ descriptorID: String) {
        guard registry.descriptor(id: descriptorID) != nil else { return }
        guard !placed.contains(where: { $0.descriptorID == descriptorID }) else { return }
        placed.append(PlacedWidget(descriptorID: descriptorID))
        syncPlacedOrder()
    }

    func remove(_ id: UUID) {
        guard let index = placed.firstIndex(where: { $0.id == id }) else { return }
        placed.remove(at: index)
        persist()
    }

    func resetToDefault() {
        undoHistory.clear()
        placed = defaultMetricIDs
            .filter { registry.descriptor(id: $0) != nil }
            .map { PlacedWidget(descriptorID: $0) }
        providerOrder = registry.providers.map(\.id)
        persistProviderOrder()
        metricOrderByProvider = LayoutOrdering.defaultMetricOrder(registry: registry)
        persistMetricOrder()
        pinnedMetricIDs = Set(defaultPinnedMetricIDs.filter { registry.descriptor(id: $0) != nil })
        persistPins()
        expandedMetricIDs = Set(defaultExpandedMetricIDs.filter { registry.descriptor(id: $0) != nil })
        defaultExpandedOnEnableIDs = []
        persistExpanded()
        persistExpandOnEnable()
        expandedProviderIDs = []
        persistSeededDefaults(Set(LayoutOrdering.knownMetricIDs(defaultMetricIDs, registry: registry)))
        persist()
    }

    /// Resets one provider's metrics, order, pins, and expand split to defaults without affecting
    /// other providers or overall provider order.
    func resetProvider(_ providerID: String) {
        guard registry.provider(id: providerID) != nil else { return }
        undoHistory.clear()

        let owned = Set(registry.descriptors(for: providerID).map(\.id))
        func defaults(_ ids: [String]) -> [String] {
            ids.filter { owned.contains($0) && registry.descriptor(id: $0) != nil }
        }

        placed = placed.filter { !owned.contains($0.descriptorID) }
            + defaults(defaultMetricIDs).map { PlacedWidget(descriptorID: $0) }

        metricOrderByProvider[providerID] = registry.descriptors(for: providerID).map(\.id)
        persistMetricOrder()

        pinnedMetricIDs.subtract(owned)
        pinnedMetricIDs.formUnion(defaults(defaultPinnedMetricIDs))
        persistPins()

        expandedMetricIDs.subtract(owned)
        expandedMetricIDs.formUnion(defaults(defaultExpandedMetricIDs))
        defaultExpandedOnEnableIDs.subtract(owned)
        persistExpanded()
        persistExpandOnEnable()

        expandedProviderIDs.remove(providerID)

        syncPlacedOrder()
    }

    func persist() {
        persistence.savePlaced(placed)
    }

    func persistProviderOrder() {
        persistence.saveProviderOrder(providerOrder)
    }

    func persistMetricOrder() {
        persistence.saveMetricOrder(metricOrderByProvider)
    }

    private func persistSeededDefaults(_ ids: Set<String>) {
        persistence.saveSeededDefaults(ids)
    }

    func metricOrder(for providerID: String) -> [String] {
        let valid = registry.descriptors(for: providerID).map(\.id)
        let saved = metricOrderByProvider[providerID] ?? []
        return LayoutOrdering.normalizedMetricIDs(saved, validIDs: valid)
    }

    func syncPlacedOrder(persistChanges: Bool = true) {
        let byDescriptor = Dictionary(
            placed.map { ($0.descriptorID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var ordered: [PlacedWidget] = []
        for providerID in orderedProviderIDs() {
            ordered.append(contentsOf: metricOrder(for: providerID).compactMap { byDescriptor[$0] })
        }
        let orderedIDs = Set(ordered.map(\.id))
        ordered.append(contentsOf: placed.filter { !orderedIDs.contains($0.id) })
        placed = ordered
        if persistChanges { persist() }
    }

}
