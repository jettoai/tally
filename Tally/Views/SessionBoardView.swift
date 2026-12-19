import SwiftUI

/// THE SESSIONS PAGE: the table of projects by Claude and Codex (`SessionTableView`), and under it the
/// folded "This Mac" section that holds what the windows cost the machine (`SessionMachineSection`).
///
/// A TAB OF ITS OWN, beside Usage and Tokens, and the three split the surface the way the questions
/// split: Usage answers "how much is left", Tokens "where did the work go", and this one "what is
/// running right now, and does anything need me".
extension PopoverRootView {
    @ViewBuilder
    var sessionsPage: some View {
        let roster = SessionRosterStore.shared
        VStack(alignment: .leading, spacing: TallyMetrics.headerToCard) {
            if TerminalJumpNotice.shared.unavailable {
                Text(L("Could not locate this session’s terminal. Refresh the session list and try again."))
                    .font(.system(size: 11)).foregroundStyle(TallyColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            sessionsTable(roster)
            if !roster.rows.isEmpty || !sessionUnclaimedCards.isEmpty {
                SessionMachineSection(rows: roster.rows, unclaimed: sessionUnclaimedCards,
                                      mark: sessionMarkedCard, store: store, settings: settings,
                                      total: ProcessFootprintStore.shared.machineTotal)
            }
            // The windows on the other Macs, after this Mac's own table (a private build's pool; the public build adds nothing).
            overlayRemoteSessions
        }
        // The Tokens tab's insets, so the two pages share a left AND a right edge and the crossfade
        // between them has nothing sliding sideways.
        .padding(12)
        .frame(width: scrollContentWidth, alignment: .leading)
        // THE TABLE IS DRAWN FROM THE SEATS TAKEN WHEN THIS PAGE APPEARS, which is what "opened" means:
        // a surface can have been up for an hour on another tab (`SessionRosterStore.beginViewingBoard`).
        .onAppear { SessionRosterStore.shared.beginViewingBoard() }
        .onDisappear { TerminalJumpNotice.shared.clear() }
        .onDisappear { SessionRosterStore.shared.endViewingBoard() }
        // THE FOOTPRINT NUMBERS ARE READ ONLY WHILE THIS PAGE IS UP, and this is the page saying so.
        // A surface sitting on the Usage tab pays nothing for them (`ProcessFootprintStore`).
        .onAppear { ProcessFootprintStore.shared.beginViewing() }
        .onDisappear { ProcessFootprintStore.shared.endViewing() }
    }

    /// THE UNCLAIMED CARDS THE PAGE WOULD DRAW RIGHT NOW: work in these checkouts that no window accounts for.
    /// What this app is watching or has acted on keeps its entry even once the work is gone, which is
    /// where a reclaim is reported (`SessionBoardGhosts.unclaimed(in:remembering:)`).
    var sessionUnclaimedCards: [ProjectLoad] {
        let reclaim = OrphanReclaimStore.shared
        return SessionBoardGhosts.unclaimed(
            in: ProcessFootprintStore.shared.machineLoad,
            remembering: Set(reclaim.watching.map(\.project) + reclaim.records.map(\.project)))
    }

    /// WHICH ROW WEARS THE MACHINE'S FLAME, taken over every live window and every leftover checkout in
    /// ONE comparison: the heaviest checkout is heaviest on its windows AND its leftovers
    /// (`SessionBoardGhosts.marked`). Only the projects with something left running are candidates.
    var sessionMarkedCard: SessionBoardGhosts.Mark? {
        let store = ProcessFootprintStore.shared
        let sessions = store.sessionProjects.map {
            SessionBoardGhosts.CardLoad(key: $0.key, root: $0.value,
                                        cpuPercent: store.footprints[$0.key]?.cpuPercent)
        }
        let ghosts = store.machineLoad.projects.filter { $0.strayProcesses > 0 }.map {
            SessionBoardGhosts.CardLoad(key: $0.root, root: $0.root,
                                        cpuPercent: $0.strayCpuPercent, unclaimed: true)
        }
        return SessionBoardGhosts.marked(heaviest: store.machineLoad.heaviest,
                                         among: sessions + ghosts)
    }
}
