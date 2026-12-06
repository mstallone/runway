import Foundation

/// Immutable catalog of installed providers and descriptors with precomputed lookup maps.
struct WidgetRegistry: Sendable {
    let providers: [Provider]
    let descriptors: [WidgetDescriptor]

    private let descriptorsByID: [String: WidgetDescriptor]
    private let providersByID: [String: Provider]
    /// Per-provider descriptors in declaration order (drives default UI metric order).
    private let descriptorsByProvider: [String: [WidgetDescriptor]]
    let limitDescriptorsByProvider: [String: [WidgetDescriptor]]
    let historyDescriptorsByProvider: [String: UsageHistoryDescriptor]
    /// Providers with at least one local spend tile (`WidgetDescriptor.isSpendTile`), precomputed
    /// once so dashboard renders and `TotalSpendCard` don't scan all descriptors on every access.
    let spendCapableProviderIDs: Set<String>

    init(providers: [Provider], descriptors: [WidgetDescriptor]) {
        self.providers = providers
        self.descriptors = descriptors
        self.descriptorsByID = Dictionary(
            descriptors.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        self.providersByID = Dictionary(
            providers.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var byProvider: [String: [WidgetDescriptor]] = [:]
        for descriptor in descriptors {
            byProvider[descriptor.providerID, default: []].append(descriptor)
        }
        self.descriptorsByProvider = byProvider
        self.limitDescriptorsByProvider = byProvider.mapValues { list in
            list.filter { !$0.limitResources.isEmpty }
        }
        self.historyDescriptorsByProvider = byProvider.compactMapValues { list in
            list.compactMap(\.historyResource).first
        }
        self.spendCapableProviderIDs = Set(descriptors.lazy.filter(\.isSpendTile).map(\.providerID))
    }

    func descriptor(id: String) -> WidgetDescriptor? { descriptorsByID[id] }
    func provider(id: String) -> Provider? { providersByID[id] }
    func descriptors(for providerID: String) -> [WidgetDescriptor] {
        descriptorsByProvider[providerID] ?? []
    }

    /// Saved order filtered to installed providers, with newly introduced providers appended in the
    /// canonical registry order — except account cards (`claude@ab12cd34`), which slot in right
    /// after their family's group so a newly discovered account appears next to its siblings
    /// instead of at the end of the dashboard. Shared by the dashboard, local API, and one-shot CLI.
    func orderedProviderIDs(savedOrder: [String]) -> [String] {
        let defaults = providers.map(\.id)
        let known = Set(defaults)
        let exactSavedFamilies = Set(
            savedOrder.lazy
                .filter { known.contains($0) }
                .map { ProviderAccountID.family(of: $0) }
        )
        let accountCardsByFamily = Dictionary(
            grouping: defaults.filter(ProviderAccountID.isAccountCard),
            by: { ProviderAccountID.family(of: $0) }
        )
        var result: [String] = []
        for id in savedOrder {
            if known.contains(id) {
                result.append(id)
            } else if ProviderAccountID.families.contains(id),
                      !exactSavedFamilies.contains(id),
                      let replacements = accountCardsByFamily[id]
            {
                // The bare runtime is absent because scoped account cards are the complete family.
                // Let those cards inherit its saved slot, unless an exact account card already has a
                // user-chosen position elsewhere in the saved order.
                result.append(contentsOf: replacements.filter { !result.contains($0) })
            }
        }
        let savedIDs = Set(result)
        for id in defaults where !savedIDs.contains(id) {
            let family = ProviderAccountID.family(of: id)
            if ProviderAccountID.isAccountCard(id),
               let anchor = result.lastIndex(where: { ProviderAccountID.family(of: $0) == family }) {
                result.insert(id, at: result.index(after: anchor))
            } else {
                result.append(id)
            }
        }
        return result
    }

    @MainActor
    static func from(_ runtimes: [ProviderRuntime]) -> WidgetRegistry {
        let providers = runtimes.map(\.provider)
        let metrics = runtimes.flatMap(\.widgetDescriptors)
        return WidgetRegistry(providers: providers, descriptors: metrics)
    }
}
