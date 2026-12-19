import SwiftUI

/// "Removed <name> · Undo", one line per account being removed, for the panel and the Settings page
/// alike (PendingRemovalStore holds the state; this only draws it). Nothing here asks a question:
/// the removal already happened on screen, and the bar is the way back for ten seconds.
struct RemovalUndoBars: View {
    private let store = PendingRemovalStore.shared

    var body: some View {
        if !store.bars.isEmpty {
            VStack(spacing: 6) {
                ForEach(store.bars) { bar in
                    HStack(spacing: 8) {
                        Text(bar.failed
                             ? String(format: L("Could not remove %@: its config folder could not be moved to the Trash."), bar.name)
                             : bar.moved ? L("Config folder moved to the Trash")
                             : String(format: L("Removed %@"), bar.name))
                            .font(.callout)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !bar.failed && !bar.moved {
                            Button(L("Undo")) { store.undo(bar.id) }
                                .buttonStyle(.borderless)
                                .fontWeight(.semibold)
                        }
                        Button { store.dismiss(bar.id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(L("Dismiss"))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}
