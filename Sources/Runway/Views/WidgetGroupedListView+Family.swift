import SwiftUI

/// Grouped multi-account provider sections for `WidgetGroupedListView`.
extension WidgetGroupedListView {
    /// Several accounts of one provider in a single card: the provider named once above it, then
    /// each account's own sub-header and rows, separated by a hairline. Every account keeps what
    /// its own card had — its plan, notices, expansion, context menu, and drag-to-reorder — and all
    /// of their meters share one set of columns.
    func familySection(_ section: DashboardSection) -> some View {
        let cards = section.cards
        let firstProvider = cards[0].group.provider
        let family = ProviderAccountID.family(of: firstProvider.id)
        let familyName = ProviderAccountID.familyDisplayName(family) ?? firstProvider.displayName
        let usableCount = cards.count { AccountAvailability.isUsable($0) }
        return VStack(alignment: .leading, spacing: density.groupedHeaderToCardSpacing) {
            ProviderFamilyHeader(
                provider: firstProvider,
                name: familyName,
                accountCount: cards.count,
                usableCount: usableCount
            )
            .highPriorityGesture(
                providerFamilyDragGesture(for: section, name: familyName, usableCount: usableCount)
            )
            .contextMenu {
                Button("Hide All \(familyName)") {
                    for card in cards {
                        container.enablement.setEnabled(false, for: card.id)
                    }
                }
                Divider()
                Button("Refresh All \(familyName)") {
                    for card in cards {
                        refreshProvider(card.id)
                    }
                }
                Button("Customize…") {
                    openCustomize(for: cards[0].id)
                }
            }
            VStack(spacing: 0) {
                ForEach(cards) { card in
                    VStack(spacing: 0) {
                        if card.id != cards[0].id {
                            CardDivider()
                        }
                        // The account's whole block is its expand target, its title line included:
                        // inside the shared card that line is part of the account's box, the way
                        // a separate card's box is everything under its header.
                        expandable(card) {
                            VStack(spacing: 0) {
                                header(card, in: section, accountTitle: accountTitle(card, familyName: familyName))
                                cardContent(card, dashedExpandedDivider: true)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, density.cardGutter)
                        }
                    }
                    .opacity(activeProviderID == card.id ? 0 : 1)
                    .reorderFrame(id: card.id, in: reorderSpaceName, store: rowFrames)
                }
            }
            .cardOutline()
        }
        .opacity(activeProviderID == section.id ? 0 : 1)
        // The whole provider is one drop target for a card or group dragged from outside it.
        .reorderFrame(id: section.id, in: reorderSpaceName, store: rowFrames)
    }

    /// An account's title inside its provider's card. A name the user gave the card is shown as
    /// written; only the derived default drops the provider prefix the header already carries.
    func accountTitle(_ card: ResolvedCard, familyName: String) -> String {
        if let custom = container.accounts.record(backingCardID: card.id)?.customLabel?.nilIfEmpty {
            return custom
        }
        return AccountCardGrouping.accountTitle(
            displayName: container.displayName(for: card.group.provider),
            familyName: familyName
        )
    }
}
