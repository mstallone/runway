import SwiftUI

/// The dashboard's drag-to-reorder: whole cards (or grouped providers) by their header, accounts
/// within a grouped provider by their sub-header, and non-tile rows within a card.
extension WidgetGroupedListView {
    func providerDragGesture(
        for card: ResolvedCard,
        in section: DashboardSection,
        accountTitle: String? = nil
    ) -> some Gesture {
        reorderDragGesture(
            id: card.id,
            coordinateSpaceName: reorderSpaceName,
            rowFrames: rowFrames,
            active: $activeProviderID,
            lift: $reorderLift,
            makeLift: { makeProviderLift(for: card, accountTitle: accountTitle, value: $0) },
            orderedIDs: { providerTargetIDs(for: card, in: section) },
            reorder: { reorderProvider(card, in: section, target: $0) }
        )
    }

    func providerFamilyDragGesture(
        for section: DashboardSection,
        name: String,
        usableCount: Int
    ) -> some Gesture {
        reorderDragGesture(
            id: section.id,
            coordinateSpaceName: reorderSpaceName,
            rowFrames: rowFrames,
            active: $activeProviderID,
            lift: $reorderLift,
            makeLift: { makeProviderFamilyLift(for: section, name: name, usableCount: usableCount, value: $0) },
            orderedIDs: { displayedSectionEntries().map(\.dropTargetID) },
            reorder: { reorderSection(draggedDropTargetID: section.id, targetDropTargetID: $0) }
        )
    }

    /// Lightweight section descriptors built from provider IDs alone so drag hit-testing never
    /// resolves metric snapshots or tile grids on every pointer move.
    private func displayedSectionEntries() -> [(dropTargetID: String, cardIDs: [String])] {
        let grouped = AccountCardGrouping.sections(groups.map(\.provider.id), cardID: { $0 }, enabled: groupsAccounts)
        return grouped.map { ids in
            let dropTargetID = (groupsAccounts && ids.count > 1) ? DashboardSection.familyID(of: ids[0]) : ids[0]
            return (dropTargetID: dropTargetID, cardIDs: ids)
        }
    }

    /// What a dragged card can be dropped on, in display order. Separate cards: every card.
    /// Grouped: an account trades places only with its provider's other accounts, and a provider
    /// with one card moves among the top-level sections, where a grouped provider is one target.
    private func providerTargetIDs(for card: ResolvedCard, in section: DashboardSection) -> [String] {
        guard groupsAccounts else { return groups.map(\.provider.id) }
        guard section.cards.count == 1 else {
            let family = ProviderAccountID.family(of: card.id)
            return groups.map(\.provider.id).filter { ProviderAccountID.family(of: $0) == family }
        }
        return displayedSectionEntries().map(\.dropTargetID)
    }

    private func reorderProvider(_ card: ResolvedCard, in section: DashboardSection, target: String) -> Bool {
        guard groupsAccounts else { return layout.reorderProvider(dragged: card.id, target: target) }
        guard section.cards.count == 1 else {
            let family = ProviderAccountID.family(of: card.id)
            let members = groups.map(\.provider.id).filter { ProviderAccountID.family(of: $0) == family }
            return layout.reorderProvider(dragged: card.id, target: target, among: members)
        }
        return reorderSection(draggedDropTargetID: card.id, targetDropTargetID: target)
    }

    private func reorderSection(draggedDropTargetID: String, targetDropTargetID: String) -> Bool {
        let entries = displayedSectionEntries()
        guard let dragged = entries.first(where: { $0.dropTargetID == draggedDropTargetID })?.cardIDs,
              let target = entries.first(where: { $0.dropTargetID == targetDropTargetID })?.cardIDs
        else { return false }
        return layout.reorderProviderSection(
            dragged: dragged,
            target: target,
            in: entries.map(\.cardIDs)
        )
    }

    func metricDragGesture(for descriptor: WidgetDescriptor, providerID: String) -> some Gesture {
        reorderDragGesture(
            id: descriptor.id,
            coordinateSpaceName: reorderSpaceName,
            rowFrames: rowFrames,
            active: $activeMetricID,
            lift: $reorderLift,
            makeLift: { makeMetricLift(for: descriptor, value: $0) },
            orderedIDs: { metricTargetIDs(for: providerID) },
            reorder: { target in
                let current = metricTargetIDs(for: providerID)
                if current.contains(expandedDividerID(for: providerID)) {
                    guard let next = LayoutStore.reordered(current, dragged: descriptor.id, target: target) else {
                        return false
                    }
                    return layout.applyMetricDividerOrder(
                        next,
                        dragged: descriptor.id,
                        dividerID: expandedDividerID(for: providerID),
                        in: providerID
                    )
                }
                return layout.reorderMetric(dragged: descriptor.id, target: target, in: providerID)
            }
        )
    }

    private func metricTargetIDs(for providerID: String) -> [String] {
        guard let group = groups.first(where: { $0.provider.id == providerID }) else {
            return []
        }
        let message = usageUnavailableMessage(for: group)
        let rows = promotedRowsIfNeeded(
            alwaysRows: resolvedRows(group.alwaysShownWidgets, hidingEmptyRows: message != nil),
            expandedRows: resolvedRows(group.expandedWidgets, hidingEmptyRows: message != nil),
            hasNotice: message != nil
        )
        let alwaysShown = rows.always.map(\.descriptor.id)
        let expanded = rows.expanded.map(\.descriptor.id)
        // The divider is a drop target whenever the expanded section is open — including a
        // links-only section (buttons but no expanded metrics), so a metric can be dragged past
        // it to tuck it below the fold even when only buttons are showing there.
        let hasExpandedContent = !expanded.isEmpty || !group.provider.visibleLinks.isEmpty
        guard hasExpandedContent, layout.isProviderExpanded(providerID) else { return alwaysShown }
        return alwaysShown + [expandedDividerID(for: providerID)] + expanded
    }

    /// Shared preview snapshot for both standalone cards and accounts inside a grouped card.
    private func cardPreview(for card: ResolvedCard, accountTitle: String? = nil) -> ReorderLift.DashboardCardPreview {
        let rows = card.isExpanded ? card.alwaysRows + card.expandedRows : card.alwaysRows
        return ReorderLift.DashboardCardPreview(
            provider: card.group.provider,
            accountTitle: accountTitle,
            plan: dataStore.plan(for: card.id),
            rows: rows.map(\.data),
            expandBoundaryIndex: card.isExpanded && !card.expandedRows.isEmpty ? card.alwaysRows.count : nil,
            limitColumns: card.limitColumns,
            errorMessage: card.message,
            errorIsConnectPrompt: dataStore.noticeIsConnectPrompt(for: card.id),
            errorAllowsRefresh: dataStore.headerNoticeAction(for: card.id) == .refresh,
            isUnavailable: AccountAvailability.isExhausted(card),
            isExpanded: card.hasExpandedContent ? card.isExpanded : nil,
            onDemandResetExpiry: card.soonestOnDemandResetExpiry
        )
    }

    private func makeProviderLift(
        for card: ResolvedCard,
        accountTitle: String?,
        value: DragGesture.Value
    ) -> ReorderLift? {
        ReorderLift.make(
            id: card.id,
            payload: .dashboardProvider(cardPreview(for: card, accountTitle: accountTitle)),
            value: value,
            frames: rowFrames.frames
        )
    }

    private func makeProviderFamilyLift(
        for section: DashboardSection,
        name: String,
        usableCount: Int,
        value: DragGesture.Value
    ) -> ReorderLift? {
        guard let first = section.cards.first else { return nil }
        let previews = section.cards.map { cardPreview(for: $0, accountTitle: accountTitle($0, familyName: name)) }
        return ReorderLift.make(
            id: section.id,
            payload: .dashboardProviderFamily(
                provider: first.group.provider,
                name: name,
                usableCount: usableCount,
                accounts: previews
            ),
            value: value,
            frames: rowFrames.frames
        )
    }

    private func makeMetricLift(for descriptor: WidgetDescriptor, value: DragGesture.Value) -> ReorderLift? {
        ReorderLift.make(
            id: descriptor.id,
            payload: .dashboardMetric(data: dataStore.data(for: descriptor)),
            value: value,
            frames: rowFrames.frames
        )
    }
}
