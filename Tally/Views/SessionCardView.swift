import SwiftUI

/// ONE SESSION'S TREND LINES ON THIS MAC: the row that opens under its load line in the Sessions page's
/// "This Mac" section (`SessionMachineRow`). The figures on that line come from `SessionCardFootprint`;
/// what a window IS (its state, its account, what it waits for) is a cell of the table (`SessionTableCell`).
///
/// The type keeps its name because the footprint and trend rows are extensions of it and because a
/// private build reads `stateDotSize` and `quietCardOpacity` off it.
struct SessionCardView: View {
    let row: SessionRosterStore.SessionRow
    /// The account list, for the identity the trend row speaks to VoiceOver with.
    let store: UsageStore
    let settings: SettingsStore
    /// Whether this row wears the machine's flame (`SessionBoardGhosts.marked`): the glyph is the load
    /// line's, and the CPU figure here takes its tint.
    var marked: Bool = false
    /// This checkout's leftovers, stated at the end of the trend row on the LAST row of the project.
    var unclaimed: ProjectLoad?
    /// Whether the machine's flame belongs to those leftovers rather than to this session.
    var unclaimedMarked: Bool = false

    /// A need, not a preference: the live figures roll to their new values and the lines behind them
    /// travel, and both are held still for a reader who has asked for that.
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    /// Dot diameter: the table's cells and a private build's machine list share it.
    static let stateDotSize: CGFloat = 7
    /// What something that cannot report itself is drawn at: quieter than the rest, still legible.
    static let quietCardOpacity: Double = 0.55

    /// Whether there is anything to open under the load line: the fields no shape is kept for or a trend.
    var hasDetail: Bool { !sessionFootprintRest.isEmpty || !sessionFootprintTrendGroups.isEmpty }

    /// What opens under a load row: the fan-out and the writing (`sessionFootprint`, nothing and no room
    /// when there are none), then the three trend lines and their ceilings (`sessionFootprintTrends`).
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            sessionFootprint
            if !sessionFootprintTrendGroups.isEmpty { sessionCardLine { sessionFootprintTrends } }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .opacity(row.isReporting ? 1 : Self.quietCardOpacity)
    }

    /// The line holding its place whether or not there is anything to put on it.
    private func sessionCardLine<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack(alignment: .leading) {
            Text(verbatim: " ").font(.caption2).hidden()
            content()
        }
    }

    /// The machine's flame: drawn on the one row, or the one leftovers line, spending the most.
    /// Amber rather than red, because red is reserved for a window that asks for somebody.
    static var flameMark: some View {
        Image(systemName: "flame.fill")
            .font(.caption2)
            .foregroundStyle(Self.flameTint)
    }

    /// The flame's colour, spelled once because the CPU figure the flame is about is drawn in it too.
    static let flameTint: Color = TallyColor.warning
}
