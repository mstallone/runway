import AppKit
import SwiftUI

/// Per-provider quick-link buttons (e.g. "Status", "Console") shown in a provider card's expanded
/// area, laid out up to three per row. Each button opens its URL in the default browser.
struct ProviderLinksView: View {
    let links: [ProviderLink]
    /// Matches the metric-row inset so the button row lines up with the rows above/below it.
    private static let horizontalInset: CGFloat = 14

    private let density = DensitySetting.compact

    /// Maximum buttons per row; fewer links use fewer columns so a lone button spans full width.
    private static let maxColumns = 3

    /// Uses eager stacks rather than `LazyVGrid` so buttons hold their positions during animated
    /// scroll content shifts instead of resetting to the viewport origin.
    var body: some View {
        let columnCount = min(Self.maxColumns, max(1, links.count))
        let rows = stride(from: 0, to: links.count, by: columnCount).map {
            Array(links[$0 ..< min($0 + columnCount, links.count)])
        }
        VStack(alignment: .leading, spacing: density.expandedGridSpacing) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(alignment: .top, spacing: density.expandedGridSpacing) {
                    ForEach(rows[rowIndex], id: \.self) { link in
                        linkButton(link)
                    }
                    // Invisible fillers keep partial last-row buttons aligned to the full-row column width.
                    ForEach(0 ..< (columnCount - rows[rowIndex].count), id: \.self) { _ in
                        Color.clear
                            .frame(maxWidth: .infinity)
                            .frame(height: 0)
                    }
                }
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .padding(.top, density.textRowPadding)
        .padding(.bottom, density.textRowPadding)
    }

    private func linkButton(_ link: ProviderLink) -> some View {
        Button {
            if let url = URL(string: link.url) {
                NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(spacing: 4) {
                Text(link.label)
                    .font(.system(size: density.supportingPointSize, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: density.supportingPointSize - 2))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel("\(link.label), opens in browser")
    }
}
