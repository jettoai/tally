import SwiftUI

/// DRAG-TO-REORDER FOR THE SESSIONS TABLE: the one gesture that arranges the rows and the floating
/// copy that follows the pointer. The account cards' drag pointed at another board (`CardReorder`,
/// `ReorderGeometry`): each row records its frame, the pointer's lifted row is hit-tested against
/// those frames, and the order changes live under the hand.
///
/// WHAT A MOVE MEANS is arranging PROJECTS, keyed by checkout directory, because a window is gone by
/// tomorrow and a checkout is not (`SessionBoardOrder`). The new order is written to the settings and
/// handed to Rust at once (`SessionPanelModel.reorder`) so the rows move now, not at the next scan.
enum SessionTableReorder {
    /// What a row is arranged by: its directory exactly as Rust holds it (the saved order is matched
    /// against that string), or nil for a row with none, which cannot be moved.
    nonisolated static func key(_ directory: String) -> String? {
        directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : directory
    }
}

extension PopoverRootView {
    /// The row a drag is carrying: where it was grabbed and which project it arranges.
    struct SessionLift {
        var grip: ReorderLift
        let key: String
        let row: FfiTableRow

        var location: CGPoint {
            get { grip.location }
            set { grip.location = newValue }
        }
        var previewCentre: CGPoint { grip.previewCentre }
        var sourceFrame: CGRect { grip.sourceFrame }
    }

    /// One drag for the whole table. The grabbed row is locked in from the drag's START location
    /// exactly once; later frames never re-hit-test it. A drag that never reaches a target changes nothing.
    func sessionsReorderGesture(_ table: FfiPanelTable, enabled: Bool) -> some Gesture {
        let listed = table.rows.compactMap { $0.directory.flatMap(SessionTableReorder.key) }
        return DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.reorderSpace))
            .updating($isSessionDragActive) { _, state, _ in state = enabled }
            .onChanged { value in
                guard enabled else { return }
                if sessionLift == nil {
                    guard let grip = ReorderLift(grabbing: value.startLocation, at: value.location, frames: cardFrames),
                          let row = table.rows.first(where: { $0.directory.flatMap(SessionTableReorder.key) == grip.id })
                    else { return }
                    sessionLift = SessionLift(grip: grip, key: grip.id, row: row)
                }
                guard var lift = sessionLift else { return }
                lift.location = value.location
                sessionLift = lift
                // The lifted row's CENTRE is what is hit-tested, exactly where the copy renders.
                guard let targetKey = reorderTarget(at: lift.previewCentre, frames: cardFrames,
                                                    excluding: lift.key, orderedIDs: listed),
                      let next = SessionBoardOrder.manualOrder(
                        moving: lift.key, onto: targetKey, listedKeys: listed, boardKeys: listed,
                        manualKeys: settings.sessionBoardOrder)
                else { return }
                withAnimation(reduceMotion ? nil : CardMotion.spring) {
                    settings.sessionBoardOrder = next
                    SessionRosterStore.shared.panelModel.reorder(next)
                }
                Haptics.snap()
            }
            .onEnded { _ in sessionLift = nil }
    }

    /// The floating copy of the row being carried, lifted off the page with a shadow.
    @ViewBuilder
    var sessionLiftPreview: some View {
        if let lift = sessionLift {
            let widths = sessionColumnWidths
            HStack(spacing: Self.sessionColumnGap) {
                Text(lift.row.name).font(.callout).lineLimit(1).frame(width: widths.name, alignment: .leading)
                Text(L(SessionTableCell.word(lift.row.claude.state))).font(.caption)
                    .frame(width: widths.cell, alignment: .leading)
                Text(L(SessionTableCell.word(lift.row.codex.state))).font(.caption)
                    .frame(width: widths.cell, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, TallyMetrics.cardPaddingH)
            .frame(height: lift.sourceFrame.height)
            .background(RoundedRectangle(cornerRadius: 6).fill(.background))
            .liftedCard(width: lift.sourceFrame.width, centre: lift.previewCentre, following: lift.location)
        }
    }
}
