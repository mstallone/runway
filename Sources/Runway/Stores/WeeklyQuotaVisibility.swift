/// Temporary dashboard filtering; saved layout and On Demand rows are never mutated.
enum WeeklyQuotaVisibility {
    private static let weeklyKeys: Set<String> = ["weekly", "geminiWeekly", "nonGeminiWeekly", "sparkWeekly"]

    /// The one weekly limit every model on the account draws from. Spending it blocks the
    /// account; the other weekly keys are independent pools.
    private static let sharedWeeklyKey = "weekly"
    /// Maps each independent-pool resource (session or weekly) to its owning weekly limit key.
    private static let independentPools: [String: String] = [
        "geminiSession": "geminiWeekly", "geminiWeekly": "geminiWeekly",
        "nonGeminiSession": "nonGeminiWeekly", "nonGeminiWeekly": "nonGeminiWeekly",
        "spark": "sparkWeekly", "sparkWeekly": "sparkWeekly"
    ]

    /// Whether `descriptor` meters the account's shared weekly limit, so that exhausting it
    /// leaves the account unusable (an independent pool's weekly does not).
    static func blocksAccount(_ descriptor: WidgetDescriptor) -> Bool {
        descriptor.limitResources.contains { $0.key == sharedWeeklyKey }
    }

    /// Whether `descriptor` meters an independent model pool (Spark, Gemini, non-Gemini) whose
    /// exhaustion leaves the rest of the account usable.
    static func isIndependentPool(_ descriptor: WidgetDescriptor) -> Bool {
        !descriptor.limitResources.isEmpty
            && descriptor.limitResources.allSatisfy { independentPools[$0.key] != nil }
    }

    /// A bounded metric with real data whose usage has reached its limit.
    private static func isExhausted(_ value: WidgetData) -> Bool {
        guard value.hasData, let limit = value.limit, limit > 0,
              value.used.isFinite, limit.isFinite else { return false }
        return value.used >= limit
    }

    /// A shared weekly limit blocks the account. Separate pools only dim the icon when every
    /// pinned metric belongs to an exhausted pool, leaving other usable pools visible.
    static func menuBarIsExhausted(
        descriptors: [WidgetDescriptor],
        pinned: [WidgetDescriptor],
        data: (WidgetDescriptor) -> WidgetData
    ) -> Bool {
        let exhausted = Set(descriptors.flatMap { descriptor -> [String] in
            guard isExhausted(data(descriptor)) else { return [] }
            return descriptor.limitResources.map(\.key)
        })
        if exhausted.contains(sharedWeeklyKey) { return true }
        return !pinned.isEmpty && pinned.allSatisfy { metric in
            metric.limitResources.contains { resource in
                independentPools[resource.key].map { exhausted.contains($0) } ?? false
            }
        }
    }

    /// Presentation copy only: preserve raw quota values for filtering, pins, and the local API.
    static func presentation(_ data: WidgetData, descriptor: WidgetDescriptor) -> WidgetData {
        guard isExhausted(data),
              let key = descriptor.limitResources.first(where: { weeklyKeys.contains($0.key) })?.key
        else { return data }
        var result = data
        switch key {
        case "geminiWeekly": result.exhaustedWeeklyTitle = "Gemini Usage Exhausted"
        case "nonGeminiWeekly": result.exhaustedWeeklyTitle = "Claude Usage Exhausted"
        case "sparkWeekly": result.exhaustedWeeklyTitle = "Spark Usage Exhausted"
        default: result.exhaustedWeeklyTitle = "Usage Exhausted"
        }
        return result
    }

    static func filter(
        _ group: ProviderGroup,
        descriptor: (PlacedWidget) -> WidgetDescriptor?,
        data: (WidgetDescriptor) -> WidgetData
    ) -> ProviderGroup {
        // Require the blocking weekly row above the caret so the reason and reset stay visible.
        let exhaustedKeys = Set(group.alwaysShownWidgets.compactMap { widget -> String? in
            guard let metric = descriptor(widget),
                  let key = metric.limitResources.first(where: { weeklyKeys.contains($0.key) })?.key,
                  isExhausted(data(metric))
            else { return nil }
            return key
        })
        guard !exhaustedKeys.isEmpty else { return group }
        let visible = group.alwaysShownWidgets.filter { widget in
            guard let metric = descriptor(widget) else { return true }
            let keys = Set(metric.limitResources.map(\.key))
            // Keep the main weekly row, rendered as an exhaustion summary, and all non-bar rows.
            guard !keys.contains("weekly"), data(metric).isBounded else { return true }
            if exhaustedKeys.contains("weekly") { return false }
            // Independent model pools only suppress their own session window.
            return !(exhaustedKeys.contains("geminiWeekly") && keys.contains("geminiSession"))
                && !(exhaustedKeys.contains("nonGeminiWeekly") && keys.contains("nonGeminiSession"))
                && !(exhaustedKeys.contains("sparkWeekly") && keys.contains("spark"))
        }
        return ProviderGroup(
            provider: group.provider,
            alwaysShownWidgets: visible,
            expandedWidgets: group.expandedWidgets
        )
    }
}

extension LayoutStore {
    /// Account applicability first, followed by reversible filtering of exhausted quota bars.
    func dashboardGroups(dataStore: WidgetDataStore) -> [ProviderGroup] {
        displayGroups(matching: dataStore.isMetricApplicable).map { group in
            var group = group
            let widgets = group.alwaysShownWidgets + group.expandedWidgets
            if dataStore.usageUnavailableMessage(
                for: group.provider.id,
                placedDescriptors: widgets.compactMap { descriptor(for: $0) }
            ) != nil {
                // Grouping may have promoted On Demand rows before the notice was known. The
                // notice fills the card, so restore their saved placement for every dashboard surface.
                group = ProviderGroup(
                    provider: group.provider,
                    alwaysShownWidgets: widgets.filter { !expandedMetricIDs.contains($0.descriptorID) },
                    expandedWidgets: widgets.filter { expandedMetricIDs.contains($0.descriptorID) }
                )
            }
            return WeeklyQuotaVisibility.filter(group, descriptor: descriptor(for:), data: dataStore.data(for:))
        }
    }
}
