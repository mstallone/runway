import SwiftUI

/// The header over a grouped account card: the provider's mark and name once, with how many
/// accounts sit beneath it. Each account inside the card carries its own `ProviderSectionHeader`
/// in its account form, which is where the plan, notices, and reordering live.
struct ProviderFamilyHeader: View {
    let provider: Provider
    let name: String
    let accountCount: Int
    /// How many of those accounts can be used right now, as far as their limits say.
    let usableCount: Int

    private let density = DensitySetting.compact
    @Environment(\.popoverPartyMode) private var partyMode

    var body: some View {
        HStack(alignment: .center, spacing: ProviderSectionHeader.itemSpacing) {
            ProviderIcon(source: provider.icon, inset: ProviderSectionHeader.markInset)
                .frame(width: density.headerIconSize, height: density.headerIconSize)
                .partyPulse(partyMode)
            Text(name)
                .font(.system(size: density.headerPointSize, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(usableCount) of \(accountCount) ready")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.leading, Theme.cardCornerRadius - density.headerIconSize * ProviderSectionHeader.markInset)
        .padding(.trailing, ProviderSectionHeader.trailingPadding)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
