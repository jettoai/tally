import SwiftUI

/// The advisor's conclusions as one card under the provider cards: a sparkle, then for each provider
/// with something to act on the provider's name and the full sentence the heading's tag only
/// abbreviates: one line per provider, the whole sentence in its hover. Nothing to say, no card.
struct AdvisorCard: View {
    let lines: [(providerID: String, sentence: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(lines, id: \.providerID) { line in
                let name = ProviderCatalog.displayName(for: line.providerID)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\u{2726}").foregroundStyle(TallyColor.ai)
                    (Text(name)
                        .font(PanelStyle.font(12.5, 600)).foregroundColor(PanelStyle.text)
                     + Text(verbatim: " \u{00B7} " + line.sentence)
                        .font(PanelStyle.font(12.5, 400)).foregroundColor(PanelStyle.text2))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // One line on the panel; the whole sentence is one hover away.
                .tallyTooltip(name, detail: line.sentence)
            }
        }
        .font(PanelStyle.font(12.5, 400))
        .padding(.horizontal, PanelStyle.cardPadH)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelCard()
    }
}
