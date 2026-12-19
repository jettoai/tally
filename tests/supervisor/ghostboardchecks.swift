import Foundation

// THE MACHINE ROLLUP DRAWN AS CARDS (Tally/Core/SessionBoardGhosts.swift, and the page that lays it
// out - Tally/Views/SessionBoardView.swift, SessionTableView.swift, SessionGhostCardView.swift).
//
// The board used to carry a Projects section above the cards: one row per checkout, the heaviest one
// flamed, and an amber count of the work no session accounts for. Most of what a row said its own
// cards said again underneath, and one WORD said two different things on one page - a row's
// `background` was work nobody is answering for, while a card's is the session's own re-parented
// jobs. What only the rollup could say moved onto the cards; the layer went (Albert, 2026-09-03).
//
// WHAT IS ASSERTED HERE is the pure half - which projects get a card, where those cards sit, and
// which card wears the flame - plus the parts that exist only inside a view and would otherwise be
// stated nowhere: that the unclaimed card is not a button, is not draggable, and is not listed under
// a filter that means "sessions that can report themselves".
func runGhostBoardChecks() {
    let tally = "/Users/x/workspace/tally"
    let sibling = "/Users/x/workspace/tally-wt1"
    let api = "/Users/x/workspace/api"

    // MARK: which projects get a card of their own

    func project(_ root: String, sessions: Int, strays: Int, cpu: Double? = nil) -> ProjectLoad {
        ProjectLoad(root: root, name: URL(fileURLWithPath: root).lastPathComponent,
                    cpuPercent: cpu, memoryBytes: 0, sessions: sessions, strayProcesses: strays)
    }
    let load = MachineLoad(projects: [project(api, sessions: 0, strays: 3),
                                      project(tally, sessions: 2, strays: 0),
                                      project(sibling, sessions: 1, strays: 1)])
    check("a card is drawn for every project with work no session accounts for",
          SessionBoardGhosts.unclaimed(in: load, remembering: []).map(\.root) == [api, sibling])
    // A PROJECT RUNNING SEVERAL SESSIONS NO LONGER PRODUCES A ROW, which the old section drew for.
    // Its cards are on the page and each states its own figures; their TOTAL is what nothing states,
    // and it is deliberately still missing rather than restored as a second layer.
    check("…and a busy project with nothing left over gets none",
          !SessionBoardGhosts.unclaimed(in: load, remembering: []).contains { $0.root == tally })
    check("a machine with nothing left over anywhere draws no such card at all",
          SessionBoardGhosts.unclaimed(in: MachineLoad(projects: [project(tally, sessions: 1,
                                                                         strays: 0)]),
                                       remembering: []).isEmpty)
    // A SUCCESSFUL RECLAIM ENDS THE LAST STRAY OF ITS CHECKOUT, which is the very thing that would
    // take the card away in the tick the record of it is written - and this card is where a reclaim
    // is reported now that the section that used to report it is gone (`SessionGhostCardView`). So
    // "Tally ended your dev server" was a sentence nobody could ever have read.
    check("a project this app has just acted in keeps its card for as long as the record lasts",
          SessionBoardGhosts.unclaimed(in: load, remembering: [tally]).map(\.root)
              == [api, tally, sibling])
    check("…and that card states no leftovers, because it no longer has any",
          SessionBoardGhosts.unclaimed(in: load, remembering: [tally])
              .first { $0.root == tally }
              .map { $0.strayProcesses == 0 && $0.strayCpuPercent == nil
                  && $0.strayMemoryBytes == 0 } == true)
    check("…and a project already drawn for its leftovers is not drawn a second time",
          SessionBoardGhosts.unclaimed(in: load, remembering: [api, sibling]).map(\.root)
              == [api, sibling])
    check("a checkout nothing has happened in is remembered by nobody",
          SessionBoardGhosts.unclaimed(in: MachineLoad(projects: []), remembering: []).isEmpty)
    // THE AMBER FIGURE COUNTS WHAT IS RUNNING, NOT WHAT IS DRAWN. A card kept for its record alone
    // has nothing unclaimed in it any more, and counting it would call for a look at something this
    // app has already dealt with.
    check("the count beside the board is of the cards with something still running in them",
          SessionBoardGhosts.running(SessionBoardGhosts.unclaimed(in: load,
                                                                  remembering: [tally])) == 2
              && SessionBoardGhosts.running(SessionBoardGhosts.unclaimed(in: load,
                                                                         remembering: [])) == 2)
    check("…and is zero on a board whose cards are all history",
          SessionBoardGhosts.running(
              SessionBoardGhosts.unclaimed(in: MachineLoad(projects: []),
                                           remembering: [tally])) == 0)

    // MARK: where the leftovers are said

    // UNDER THE PROJECT'S LAST SESSION CARD, as a footnote rather than as a card of its own. Every
    // unclaimed reading used to take a seat in the grid, which on a live board was two defects: a
    // three-line card in a row as tall as the session card beside it, and every card after it
    // pushed one seat along so the columns stopped standing project beside project (Albert, on the
    // board's first day, 2026-09-03).
    check("a project's leftovers are written under the LAST session card of that project",
          SessionBoardGhosts.seating(sessionDirectories: [tally, sibling, tally],
                                     unclaimed: [tally])
              == .init(seats: [.session(0), .session(1), .session(2)], footnotes: [2: tally]))
    check("…and no card of its own is drawn for it",
          SessionBoardGhosts.seating(sessionDirectories: [tally], unclaimed: [tally]).seats
              == [.session(0)])
    // A CARD IS MATCHED BY CONTAINMENT, NEVER BY TWO STRINGS BEING EQUAL, which is the rule the
    // strays themselves are filed by: a session started one directory deeper is still a session of
    // that project, and an equality test would send its reading to the end of the board where it
    // reads as a checkout nobody on the page is working in.
    check("a session working inside the project carries that project's footnote",
          SessionBoardGhosts.seating(sessionDirectories: [tally + "/apps/web", sibling],
                                     unclaimed: [tally]).footnotes == [0: tally])
    check("…and two sessions at different depths of one project put it on the last of them",
          SessionBoardGhosts.seating(sessionDirectories: [tally + "/apps/web", sibling, tally],
                                     unclaimed: [tally]).footnotes == [2: tally])
    // AND CONTAINMENT IS ON PATH COMPONENTS RATHER THAN CHARACTERS, which the shared rule already
    // guarantees (`MachineLoadRollup.project`): `tally-wt1` starts with `tally` and is a different
    // project, so its card must not adopt the other one's leftovers.
    check("a sibling whose name merely starts the same way takes no footnote",
          SessionBoardGhosts.seating(sessionDirectories: [sibling], unclaimed: [tally])
              == .init(seats: [.session(0), .unclaimed(tally)], footnotes: [:]))
    // A worktree lives inside its repository, and both can have leftovers: the nearer root wins, so
    // each reading lands on the card actually working in it.
    check("a worktree's card takes the worktree's leftovers, not the repository's",
          SessionBoardGhosts.seating(sessionDirectories: [tally + "/.worktrees/feat", tally],
                                     unclaimed: [tally, tally + "/.worktrees/feat"])
              == .init(seats: [.session(0), .session(1)],
                       footnotes: [0: tally + "/.worktrees/feat", 1: tally]))
    // The state this card exists for: the session closed and its dev server did not. There is no
    // card to write under, so it takes one of its own, at the end of the board.
    check("a project with no session card left is the one that still gets a card",
          SessionBoardGhosts.seating(sessionDirectories: [tally], unclaimed: [api, sibling])
              == .init(seats: [.session(0), .unclaimed(api), .unclaimed(sibling)],
                       footnotes: [:]))
    // A session that published no directory is arranged by nothing and can carry no footnote.
    check("…as it does when the only card on the board says nothing about where it is",
          SessionBoardGhosts.seating(sessionDirectories: [nil], unclaimed: [tally])
              == .init(seats: [.session(0), .unclaimed(tally)], footnotes: [:]))
    // THE STATE SORT NO LONGER NEEDS A RULE OF ITS OWN. It used to send every unclaimed card to the
    // end, because a card answering no state cannot be seated among cards sorted by state; the only
    // cards that were ever seated among them are footnotes now, and they travel with the card they
    // are written on whatever order that card is in.
    check("the footnote follows its card into whatever order the board is in",
          SessionBoardGhosts.seating(sessionDirectories: [tally, sibling, tally],
                                     unclaimed: [tally]).footnotes == [2: tally]
              && SessionBoardGhosts.seating(sessionDirectories: [tally, tally, sibling],
                                            unclaimed: [tally]).footnotes == [1: tally])
    check("…and a project nobody is working in goes last in either of them",
          SessionBoardGhosts.seating(sessionDirectories: [tally, sibling],
                                     unclaimed: [tally, api]).seats
              == [.session(0), .session(1), .unclaimed(api)])
    check("a board of unclaimed cards and no sessions is just those cards",
          SessionBoardGhosts.seating(sessionDirectories: [], unclaimed: [api]).seats
              == [.unclaimed(api)])
    check("…and an ordinary board draws exactly its sessions",
          SessionBoardGhosts.seating(sessionDirectories: [tally, sibling], unclaimed: [])
              == .init(seats: [.session(0), .session(1)], footnotes: [:]))
    // UNDER CONNECTED THE BOARD LISTS SESSIONS THAT CAN REPORT THEMSELVES, and a checkout with no
    // card left reports nothing by construction. THE FOOTNOTES STAY: one is a fact about the
    // checkout a card the filter DID list is working in, which is not a thing the filter narrows.
    check("the filter holds back the cards of checkouts nobody is working in",
          SessionBoardGhosts.seating(sessionDirectories: [tally], unclaimed: [tally, api],
                                     listsUnclaimedCards: false)
              == .init(seats: [.session(0)], footnotes: [0: tally]))
    // A ROOT NOBODY COULD NAME IS NOT A PATH, and an empty one is a prefix of every path on the
    // machine: matched by containment it would win for any directory no real checkout claimed and
    // write one project's footnote under half the board (codex review of a54059c). The match
    // refuses it (`MachineLoadRollup.project(of:roots:)`), so it owns no session card.
    check("a root nobody could name takes no session's footnote",
          SessionBoardGhosts.seating(sessionDirectories: [tally, api], unclaimed: [""])
              == .init(seats: [.session(0), .session(1), .unclaimed("")], footnotes: [:]))
    // BUT IT DOES TAKE A CARD, which is the whole of what this page can still do for it. A reclaim
    // whose tree the machine would not place is recorded with an empty project on purpose - the
    // kill happens and has to be reported (`OrphanReclaimStore.round`) - and the project inbox
    // cannot take that one, having no repository to write into. Refusing it here as well left a
    // tree this app really did SIGTERM and SIGKILL reported nowhere at all (codex review of
    // b226640).
    check("a reclaim this app could not file under a project still gets a card of its own",
          SessionBoardGhosts.unclaimed(in: MachineLoad(projects: []), remembering: [""])
              .map(\.root) == [""])
    // AND IT IS NAMED FOR WHAT IT IS. `URL(fileURLWithPath: "").lastPathComponent` is the empty
    // string, so the card that shape produced carried no name at all, which is worse than the
    // silence it replaced.
    check("…under a word rather than the blank a path component would have given it",
          SessionBoardGhosts.unclaimed(in: MachineLoad(projects: []), remembering: [""])
              .first.map { !$0.name.isEmpty && $0.name == L("unknown project") } == true)
    check("…last on the board, behind every checkout that has a name to be looked up by",
          SessionBoardGhosts.unclaimed(in: load, remembering: [tally, ""]).map(\.root)
              == [api, tally, sibling, ""])
    // It is a card kept for a record, so it counts for what the page has to DRAW and not for the
    // amber figure, which is a call to look at something still running.
    check("…counted as a card the page must show and not as work anybody has to act on",
          SessionBoardGhosts.running(
              SessionBoardGhosts.unclaimed(in: MachineLoad(projects: []), remembering: [""])) == 0)

    // MARK: which card wears the flame

    let cards = [SessionBoardGhosts.CardLoad(key: "100", root: tally, cpuPercent: 40),
                 SessionBoardGhosts.CardLoad(key: "200", root: tally, cpuPercent: 260),
                 SessionBoardGhosts.CardLoad(key: "300", root: sibling, cpuPercent: 900)]
    // A mark on every card of a busy project points at nothing, so it goes to the card spending the
    // most of its own - which is the card somebody opening this board is looking for.
    check("the heaviest project's mark lands on its busiest card",
          SessionBoardGhosts.marked(heaviest: tally, among: cards) == .session("200"))
    check("…and on the only card of a project running one session",
          SessionBoardGhosts.marked(heaviest: sibling, among: cards) == .session("300"))
    // Below a whole core nothing is marked at all (`MachineLoadRollup.markedAbovePercent`), which
    // reaches here as no heaviest project.
    check("a quiet machine marks nobody",
          SessionBoardGhosts.marked(heaviest: nil, among: cards) == nil)
    // Under Connected the unclaimed cards are not listed at all, so a checkout whose only card is
    // one of those has its mark on a card the filter is holding back, and nothing is flamed.
    check("a heaviest project with no card handed in at all is flamed nowhere",
          SessionBoardGhosts.marked(heaviest: api, among: cards) == nil)
    // AND THE UNCLAIMED CARD IS IN THE SAME COMPARISON, ON ITS OWN LEFTOVERS. The mark is decided on
    // a CHECKOUT, and a checkout costs what its sessions and its leftovers cost together: a project
    // reading 205% because one session spends 5 and an abandoned dev server spends 200 handed its
    // flame to the 5% card, pointing the eye at the one thing on that board doing nothing wrong.
    check("the mark lands on the leftovers when the leftovers are what the checkout is burning",
          SessionBoardGhosts.marked(
              heaviest: tally,
              among: [.init(key: "100", root: tally, cpuPercent: 5),
                      .init(key: tally, root: tally, cpuPercent: 200, unclaimed: true)])
              == .unclaimed(tally))
    check("…and stays on the session card when the session is the busier of the two",
          SessionBoardGhosts.marked(
              heaviest: tally,
              among: [.init(key: "100", root: tally, cpuPercent: 300),
                      .init(key: tally, root: tally, cpuPercent: 200, unclaimed: true)])
              == .session("100"))
    // The state this card exists for: the session has ended and the work has not, so the only card
    // that project has is the one wearing the mark.
    check("…and a checkout whose sessions have all ended wears it on the only card it has",
          SessionBoardGhosts.marked(
              heaviest: api,
              among: cards + [.init(key: api, root: api, cpuPercent: 400, unclaimed: true)])
              == .unclaimed(api))
    // Two cards on one figure would otherwise trade the mark from tick to tick, which is the flicker
    // the board's stable order was written to stop. The smaller key wins, as it does one file over.
    check("two cards on the same figure settle the mark on the key rather than on the order",
          SessionBoardGhosts.marked(
              heaviest: tally,
              among: [.init(key: "900", root: tally, cpuPercent: 300),
                      .init(key: "100", root: tally, cpuPercent: 300)]) == .session("100")
              && SessionBoardGhosts.marked(
                  heaviest: tally,
                  among: [.init(key: "100", root: tally, cpuPercent: 300),
                          .init(key: "900", root: tally, cpuPercent: 300)]) == .session("100"))
    // A card whose tree has not been read twice yet has no rate, and it must not beat one that has.
    check("a card with no rate yet does not take the mark from a card with one",
          SessionBoardGhosts.marked(
              heaviest: tally,
              among: [.init(key: "100", root: tally, cpuPercent: nil),
                      .init(key: "200", root: tally, cpuPercent: 1)]) == .session("200"))

    // MARK: the parts that only exist inside a view

    let page = (try? String(contentsOfFile: "Tally/Views/SessionBoardView.swift",
                            encoding: .utf8)) ?? ""
    let machine = (try? String(contentsOfFile: "Tally/Views/SessionMachineSection.swift",
                            encoding: .utf8)) ?? ""
    let ghost = (try? String(contentsOfFile: "Tally/Views/SessionGhostCardView.swift",
                             encoding: .utf8)) ?? ""
    // Both halves of the card's footprint, split at the repo's line cap along the seam its own
    // header names: the value line stayed and the trend row - where the leftovers are now stated -
    // became a file of its own. Read as one string so a line moving between them stays asserted.
    let card = ["Tally/Views/SessionCardFootprint.swift", "Tally/Views/SessionCardTrendRow.swift",
                "Tally/Views/SessionCardTrendLadder.swift"]
        .compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }.joined()
    // The card's first line and the mark that rides on it (`sessionCardHeadline`, `flameMark`).
    let state = (try? String(contentsOfFile: "Tally/Views/SessionCardView.swift",
                             encoding: .utf8)) ?? ""
    // THE READING ITSELF, and both of the shapes the board states it in: a whole line on the card of
    // a checkout nobody is working in any more, and a mark at the end of a session card's trend row
    // (`SessionUnclaimedFootnote`, `SessionLeftoversMark`, one file because they are one reading).
    let footnote = (try? String(contentsOfFile: "Tally/Views/SessionUnclaimedFootnote.swift",
                                encoding: .utf8)) ?? ""
    let session = (try? String(contentsOfFile: "Tally/Views/SessionCardView.swift",
                               encoding: .utf8)) ?? ""
    check("the seven sources this suite reads are readable",
          !page.isEmpty && !machine.isEmpty && !ghost.isEmpty && !card.isEmpty && !state.isEmpty
              && !footnote.isEmpty && !session.isEmpty)
    // THE LAYER IS GONE, not merely unused: two files went with it, and a page that still drew
    // either section would be saying everything twice however good the cards are.
    check("the page draws no rollup section and no reclaim section above the cards",
          !page.contains("sessionsProjectRollup") && !page.contains("sessionsReclaimNotes")
              && !FileManager.default.fileExists(atPath: "Tally/Views/SessionBoardRollup.swift")
              && !FileManager.default.fileExists(atPath: "Tally/Views/SessionBoardReclaim.swift"))
    // The reclaim rows themselves are NOT gone: they moved onto the card of the project they are
    // about, which is the one surface that answers "is it about to do that again".
    check("…the reclaim rows now being drawn with the leftovers of the project they are about",
          footnote.contains("OrphanReclaimStore.shared.watching.filter { $0.project == root }")
              && footnote.contains("OrphanReclaimStore.shared.records.filter { $0.project == root }")
              && footnote.contains("reclaimRow(icon: \"eye\", tint: TallyColor.warning"))
    // ONE READING FOR BOTH PLACES IT IS DRAWN, which is the whole reason it is a file: a reading
    // written twice drifts twice, and this one is written on the card of a checkout whose sessions
    // have ended AND stated at the end of a session card's trend row. The two shapes differ, the
    // spellings do not - every word and figure comes off the same set of functions.
    check("the leftovers are drawn from one reading, on the session card and on the unclaimed one",
          footnote.contains("struct SessionUnclaimedFootnote: View")
              && footnote.contains("struct SessionLeftoversMark: View")
              && ghost.contains("SessionUnclaimedFootnote(project: project)")
              && card.contains("SessionLeftoversMark(project: leftovers,"
                               + " flamed: unclaimedMarked)"))
    // AND UNDER A SESSION CARD IT IS A MARK RATHER THAN A LINE (Albert, 2026-09-03). A line of its
    // own is what a card spends on a reading most of its neighbours do not have, and the figures on
    // it are the same KIND the trend row already holds; what does not fit on a row - the sentence,
    // the watch list, what this app has already ended - is one hover away instead.
    check("the reading under a session card is a mark on the trend row, not a line under the card",
          !session.contains("SessionUnclaimedFootnote(")
              && !footnote.contains("namesItself")
              && card.contains("private var leftoversMark: some View")
              // AND THE MARK SAYS WHAT THE READING IS RATHER THAN WHAT THIS APP MIGHT DO ABOUT IT.
              // The turning arrow it wore was the reclaim vocabulary and was read as RELOAD on the
              // board, a refresh control being what that glyph is everywhere else in this app and
              // one of them being on this same surface (Albert, 2026-09-03, twice).
              && footnote.contains("Image(systemName: \"circle.dashed\")")
              && !footnote.contains("Image(systemName: \"arrow.counterclockwise\")"))
    // AND IT IS LAID OUT INSIDE THE ROW'S CANDIDATE LIST, not after it: the ladder measures what
    // is in a candidate, so a fourth group beyond the row is a group the ladder never made room for
    // - the card would give up its width instead of a ceiling (`sessionFootprintTrends`).
    let candidate = (card.components(separatedBy: "private func trendRow(").last ?? "")
        .components(separatedBy: "\n    }").first ?? ""
    check("…inside the candidates, so a narrow card drops a ceiling rather than truncating it",
          candidate.contains("ForEach(trends) { trend in") && candidate.contains("leftoversMark")
              && card.contains("if let count = shape.leftovers {"))
    check("…and the ladder's copy of the mark is the mark's own pieces in its own order",
          footnote.contains("HStack(spacing: SessionCardView.trendSpacing) {\n            Image(systemName: \"circle.dashed\")")
              && card.contains("HStack(spacing: SessionCardView.trendSpacing) {\n                    Image(systemName: \"circle.dashed\")")
              && card.contains("if shape.leftoversFlamed { SessionCardView.flameMark }")
              && footnote.contains(".lineLimit(1).fixedSize()")
              && card.contains(".lineLimit(1).fixedSize()"))
    // AND THE ROW IS DRAWN FOR THE LEFTOVERS ALONE. The groups are built from a footprint the store
    // has read, and a project's last session can be one whose tree could not be read on this tick;
    // the checkout's leftovers are a reading about the DIRECTORY and are known either way.
    check("…and a card whose own tree could not be read still states them",
          card.contains("if !trends.isEmpty || leftovers != nil {"))
    // NOTHING IS COUNTED THAT IS NO LONGER RUNNING: a card kept for its record alone has no
    // leftovers left, and a mark reading "0" would be calling for a look at something this app has
    // already dealt with.
    check("…and states nothing at all once the last of them has been ended",
          card.contains("guard let unclaimed, unclaimed.strayProcesses > 0 else { return nil }"))
    // NOT A SESSION, AND IT NEVER PRETENDS TO BE ONE: no terminal to jump to, so no button, no
    // hover and no pointer; no session to arrange by, so no grip and no frame for the drag to
    // hit-test against. Each of these is a promise the card would otherwise make and not keep.
    // Asked of the CODE rather than of the file: both of these explain in prose that they are not
    // buttons and what a press on them therefore does, and an assertion that cannot tell a comment
    // from a modifier would be red for the very sentence that documents it.
    func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
    check("the unclaimed card is not a button and answers no pointer",
          !code(ghost).contains("Button") && !code(ghost).contains("onHover")
              && !code(ghost).contains("onTapGesture") && !code(ghost).contains("tallyTooltip"))
    // NO FRAME, WHICH IS WHAT PUTS IT OUT OF THE DRAG'S REACH: the gesture looks a grabbed point up
    // in the frames the cards registered, and this card registers none (`sessionsGrid`).
    check("…and is not offered to the drag at all",
          !code(ghost).contains("dragHandle") && !code(ghost).contains("showsDragHandle")
              && !code(ghost).contains("cardFrame"))
    // THE FOOTNOTE'S CLAIM IS NARROWER, AND SAYING THE CARD'S WOULD BE FALSE. The drag lives on the
    // GRID rather than on a card (`sessionsGrid` hangs it on the `LazyVGrid`), so a hand that
    // starts inside a footnote is dragging the session card it is written on - which is correct,
    // and which an assertion reading "not offered to the drag at all" would have denied while only
    // ever looking at this leaf's own source (codex review of b226640). What is true of the leaf is
    // that it adds no target: no button, no hover, no grip, and no frame of its own for the
    // hit-test to find, so everything it is drawn inside keeps answering for it.
    //
    // ASKED OF THE LINE-SHAPED FORM ALONE, which is the half this is true of: the mark that states
    // the same reading at the end of a session card's trend row DOES answer a hover, deliberately
    // and as the one exception on this board (`SessionLeftoversMark` carries what earns it). So the
    // file is cut at that type and the claim is made about the view above it.
    let footnoteOnly = footnote.components(separatedBy: "struct SessionLeftoversMark").first ?? ""
    check("the footnote registers no target of its own, so presses and drags belong to its card",
          !code(footnoteOnly).contains("Button") && !code(footnoteOnly).contains("onHover")
              && !code(footnoteOnly).contains("onTapGesture")
              && !code(footnoteOnly).contains("tallyTooltip")
              && !code(footnoteOnly).contains("dragHandle")
              && !code(footnoteOnly).contains("showsDragHandle")
              && !code(footnoteOnly).contains("cardFrame")
              && !code(footnoteOnly).contains("gesture"))
    // AND THE MARK TAKES A HOVER AND NOTHING ELSE. A session card is one `Button`, and anything on
    // it that swallowed a press would put a dead patch on the way to that terminal; a hover is the
    // one channel that costs the press nothing.
    check("…while the mark answers a hover and still takes no press of its own",
          footnote.contains(".tallyTooltip(blocks: blocks,")
              && !code(footnote).contains("Button") && !code(footnote).contains("onTapGesture")
              && !code(footnote).contains("gesture"))
    // WHICH IS WHAT KEEPS THE CARD IT IS WRITTEN ON WHOLE. What makes the press land is WHERE the
    // reading is drawn - inside the button's label - so that is what is asserted here, by position.
    // The check that stood here read the card's accessibility hint instead, which says what the
    // CARD does and nothing at all about the reading's place in it (codex review of b226640). It
    // now travels with the trend row, which is inside that same label.
    let labelEnd = session.range(of: "}\n        .buttonStyle(.plain)")
    let footnoteDrawn = session.range(of: "sessionCardLine { sessionFootprintTrends }")
    // AS TALL AS WHATEVER IT IS SEATED BESIDE. A grid row is as tall as the tallest card in it, and
    // an unclaimed card is three lines where a session card is five: laid out at its own height it
    // stopped halfway down its cell (Albert, 2026-09-03). Its own lines stay against the top.
    check("the unclaimed card fills the height of the row it is seated in",
          ghost.contains(".frame(maxWidth: .infinity, maxHeight: .infinity,"
                         + " alignment: .topLeading)"))
    // Drawn at the board's existing word for "quieter than the others and every bit as true", from
    // the one constant the session card already spells it with.
    check("…drawn at the same opacity a card that cannot report itself is",
          ghost.contains(".opacity(SessionCardView.quietCardOpacity)")
              && ((try? String(contentsOfFile: "Tally/Views/SessionCardView.swift",
                               encoding: .utf8)) ?? "")
                  .contains("static let quietCardOpacity: Double = 0.55"))
    // AND IT SAYS WHAT IT IS COUNTING. The figure is one per CARD - checkouts with something still
    // running in them (`running`) - and beside four counts of sessions, under a word the cards
    // spend on a count of PROCESSES, "4 leftovers" read as four processes: a single project with
    // eight of them would have said "1" (codex review of 85a6319). The unit is in the label, and
    // the count word is chosen where the bundle is, exactly as the cards choose `proc`/`procs`.
    //
    // AND IT IS SPELLED AS SHORT AS SAYING BOTH NOUNS ALLOWS, because this row has to fit the
    // narrowest surface it is drawn on and this item is what made it not: measured on a live
    // single-column panel in English, `4 projects with leftovers` was drawn as
    // `4 projects with leftov…` (380pt, 2026-09-03). The counted noun stays `projects`, which is
    // the whole of what the change above bought; the preposition is what went.
    check("the summary count names its unit, the figure being one per checkout rather than per job",
          machine.contains("L(leftovers == 1 ? \"leftover project\" : \"leftover projects\")")
              && machine.contains("let leftovers = SessionBoardGhosts.running(unclaimed)"))
    // The page shows the folded "This Mac" section when there is a window or leftover work to report,
    // and the count is taken over every unclaimed card (the filter that narrowed it is gone).
    check("the machine section is drawn when there is a window or leftover work, from the one list of unclaimed cards",
          page.contains("if !roster.rows.isEmpty || !sessionUnclaimedCards.isEmpty {")
              && page.contains("unclaimed: sessionUnclaimedCards,"))
    // ONE SPELLING OF THE SET, because two surfaces take it: the page seats it and the drag freezes
    // it, and two readings would freeze a drag against a set the page never drew.
    check("the unclaimed cards are read from one place, which the page hands the machine section",
          page.contains("var sessionUnclaimedCards: [ProjectLoad]")
              && page.contains("unclaimed: sessionUnclaimedCards,"))
    // AND THE MACHINE'S FLAME IS FROZEN WITH THEM, WHOLE. It was frozen in PART for a day, which is
    // worse than either extreme: the copy's leftovers read the grab's answer while the copy's own
    // headline and every seated card read the mark live, so a sampler tick that moved the mark
    // mid-carry lit two flames on one page - the copy's stale one and the live one wherever it had
    // gone - or lit both halves of the copy at once (codex review of fceaeec; 4e73a24 froze the
    // leftovers and left the other two live, which is how a half-frozen page got shipped).
    //
    // ASSERTED AS A CARRY RATHER THAN AS TWO CALLS TO ONE PREDICATE. What stood here compared a
    // `markedAtGrab` predicate on two unrelated arguments, which says only that the function is not
    // constant and left the COMBINATION - a frozen leftovers flag beside a live headline - locked in
    // as the expectation. What the page has to keep is a property of the whole placement, so the
    // mark is taken at a grab, the machine is allowed to move it three different ways, and the page
    // is asked what it draws. That predicate is now one line inside the placement, which is the
    // other half of the same repair: there is no longer a half-answer for a caller to reach.
    let carried = "100"
    func heaviest(_ cards: [SessionBoardGhosts.CardLoad]) -> SessionBoardGhosts.Mark? {
        SessionBoardGhosts.marked(heaviest: tally, among: cards)
    }
    /// What the page draws while THIS card is in the hand, stating that checkout's leftovers.
    func drawn(_ mark: SessionBoardGhosts.Mark?) -> SessionBoardGhosts.FlamePlacement {
        SessionBoardGhosts.placement(mark, carrying: carried, footnote: tally)
    }
    // The grab: the checkout is heaviest on its LEFTOVERS rather than on the session being carried.
    let atGrab = heaviest([.init(key: carried, root: tally, cpuPercent: 5),
                           .init(key: tally, root: tally, cpuPercent: 200, unclaimed: true)])
    check("the grab finds the flame on the leftovers the carried card is stating",
          atGrab == .unclaimed(tally))
    // And the three ways the machine can move it before the hand opens again.
    let ontoTheCarriedSession = heaviest([.init(key: carried, root: tally, cpuPercent: 300),
                                          .init(key: tally, root: tally, cpuPercent: 20,
                                                unclaimed: true)])
    let ontoAnotherCard = heaviest([.init(key: carried, root: tally, cpuPercent: 5),
                                    .init(key: "200", root: tally, cpuPercent: 400)])
    let goneAltogether = SessionBoardGhosts.marked(heaviest: nil, among: [])
    check("…and the machine really can move it three ways while the hand is closed",
          ontoTheCarriedSession == .session(carried) && ontoAnotherCard == .session("200")
              && goneAltogether == nil)
    // THE PAGE GOES ON DRAWING THE GRAB'S ANSWER, in all three, and in the one place the grab put
    // it: the leftovers the copy is carrying.
    check("the copy draws the flame the grab found, wherever the machine has since moved it",
          drawn(atGrab) == SessionBoardGhosts.FlamePlacement(carriedLeftovers: true)
              && drawn(atGrab) != drawn(ontoTheCarriedSession)
              && drawn(atGrab) != drawn(ontoAnotherCard)
              && drawn(atGrab) != drawn(goneAltogether))
    check("…both of the copy's positions coming from that one snapshot",
          drawn(ontoTheCarriedSession)
              == SessionBoardGhosts.FlamePlacement(carriedHeadline: true)
              && drawn(ontoAnotherCard)
                  == SessionBoardGhosts.FlamePlacement(seat: .session("200")))
    // EXACTLY ONE FLAME ON THE PAGE AT EVERY INSTANT, carried or seated, which is the property the
    // half-frozen version broke: a mark names one card, so the page lights one card, and a mark
    // that names nobody lights nothing.
    for mark in [atGrab, ontoTheCarriedSession, ontoAnotherCard, goneAltogether] {
        check("the whole board draws one flame, or none when the machine names no checkout",
              drawn(mark).lit == (mark == nil ? 0 : 1)
                  && SessionBoardGhosts.placement(mark, carrying: nil, footnote: nil).lit
                      == (mark == nil ? 0 : 1))
    }
    // AND A CARRIED CARD'S SEAT IS NEVER ALSO LIT, because the grid draws that seat empty while the
    // card is in flight: reported to both, the count would be right and one of them invisible.
    check("…and never on the seat of the card that is in the hand",
          drawn(ontoTheCarriedSession).seat == nil && drawn(atGrab).seat == nil
              && drawn(ontoAnotherCard).carriedHeadline == false
              && drawn(ontoAnotherCard).carriedLeftovers == false)
    // At rest the mark is simply the seated one, which is the state the board spends its life in.
    check("…and with nothing in the hand the flame is on whichever card the machine names",
          SessionBoardGhosts.placement(.unclaimed(tally), carrying: nil, footnote: nil)
              == SessionBoardGhosts.FlamePlacement(seat: .unclaimed(tally)))
    // A MARK ON SOMEBODY ELSE'S LEFTOVERS IS SOMEBODY ELSE'S, and a card carrying no leftovers at
    // all - which is most of them - can never light that half.
    check("…the copy's leftovers lighting for its own checkout and for no other",
          drawn(.unclaimed(api)) == SessionBoardGhosts.FlamePlacement(seat: .unclaimed(api))
              && SessionBoardGhosts.placement(.unclaimed(tally), carrying: carried, footnote: nil)
                  == SessionBoardGhosts.FlamePlacement(seat: .unclaimed(tally)))
    // The reclaim rows are kept by a store the page reads, so what a card is kept FOR is stated
    // where the cards are decided rather than left to the view that draws them.
    check("a card is kept for what this app is watching and what it has done",
          page.contains("remembering: Set(reclaim.watching.map(\\.project)"
                        + " + reclaim.records.map(\\.project))"))
    // ONE WORD, ONE MEANING. The card's own field says what it is counting now, and the page no
    // longer uses the bare word anywhere - which is what stopped it meaning two things at once.
    check("a session's own re-parented jobs are called background jobs on the card",
          card.contains("backgroundUnit: L(\"background jobs\")"))
    for source in [page, machine, ghost, card] {
        check("…and the bare word is on no surface of this page",
              !source.contains("L(\"background\")"))
    }
    // MARK: where the machine's flame is drawn

    // DRAWN ONLY WHEN IT IS TRUE, AND NOTHING HELD OPEN FOR IT WHEN IT IS NOT. It began as a
    // reserved slot in front of the title, which is how the rollup row it came off did it, and on a
    // grid of cards that is the wrong trade: the empty slot showed up as a gap between the state dot
    // and the project name on every card on the board (Albert, on the first live capture,
    // 2026-09-03). Both halves are pinned, because either alone comes back as the same defect.
    check("the flame is one shared glyph, drawn only on the card that wears it",
          state.contains("static var flameMark: some View")
              && machine.contains("if marked { SessionCardView.flameMark }")
              && ghost.contains("if marked { SessionCardView.flameMark }"))
    check("…and nothing is reserved for it, in either card, at any width",
          !state.contains("flameSlot") && !machine.contains("flameSlot") && !ghost.contains("flameSlot")
              && !state.contains(": .clear)"))
    /// The load line alone, cut out of the section's file: that file draws several things, and "the
    /// title comes before the mark" asked of the whole of it would be green for any of them.
    let headline = (machine.components(separatedBy: "private func line(")
        .dropFirst().first ?? "").components(separatedBy: "\n    }").first ?? ""
    check("the harness really cut out the headline", headline.contains("Text(row.title)"))
    // AFTER THE TITLE, WHICH TAKES THE ROOM: the title keeps the leading edge whatever else the line carries.
    func before(_ first: String, _ second: String, in text: String) -> Bool {
        guard let a = text.range(of: first), let b = text.range(of: second) else { return false }
        return a.lowerBound < b.lowerBound
    }
    check("the title leads the headline and the mark comes after the title's room",
          before("Text(row.title)", ".frame(maxWidth: .infinity, alignment: .leading)", in: headline)
              && before(".frame(maxWidth: .infinity, alignment: .leading)", "if marked { SessionCardView.flameMark }", in: headline))
    // The unclaimed card has no grip, so the mark sits in that same place with nothing after it -
    // and the name still leads, exactly as it does one card over.
    let ghostHead = (ghost.components(separatedBy: "private var headline: some View {")
        .dropFirst().first ?? "").components(separatedBy: "\n    }").first ?? ""
    check("the harness really cut out the unclaimed card's headline",
          ghostHead.contains("Text(verbatim: project.name)"))
    check("…which leads with the name and wears the mark at its trailing end",
          before("Text(verbatim: project.name)", "Spacer(minLength: 6)", in: ghostHead)
              && before("Spacer(minLength: 6)", "if marked { SessionCardView.flameMark }",
                        in: ghostHead))
    // AND THE GRID ASKS WHICH KIND OF CARD THE ONE ANSWER LANDED ON, rather than marking the
    // sessions first and handing the leftovers whatever was left over: one comparison, both kinds
    // of card in it (`SessionBoardGhosts.marked`).
    check("each row asks the one answer whether it is the one",
          machine.contains("marked: mark == .session(row.id)")
              && machine.contains("marked: mark == .unclaimed(project.root)")
              && !machine.contains("orphanedMark"))
    check("…and a flame on the session lights the reading it is about, not the leftovers' count, through the one spelling",
          card.contains("SessionLeftoversMark(project: leftovers,"
                        + " flamed: unclaimedMarked)"))
    check("…and the leftovers are handed in on what they alone are spending",
          page.contains("cpuPercent: $0.strayCpuPercent, unclaimed: true"))
    // AND WHERE THE LEFTOVERS ARE A MARK ON THE TREND ROW, THE FLAME IS DRAWN BESIDE THEIR COUNT.
    // The mark says which card is burning the machine's cores, and on a card whose project is
    // heaviest on its LEFTOVERS the session is not the thing burning them: a flame on that headline
    // would point the eye at the one session on the board doing nothing wrong
    // (`SessionBoardGhosts.marked` was written for exactly this shape).
    check("the leftovers wear the mark beside their own count",
          footnote.contains("if flamed { SessionCardView.flameMark }")
              && before("Text(verbatim: \"\\(project.strayProcesses)\")",
                        "if flamed { SessionCardView.flameMark }", in: footnote))
    // AND THE SESSION'S OWN CPU FIGURE IS WHAT THE FLAME LIGHTS WHEN IT IS THE SESSION'S. The mark
    // names a card; the amber on the figure names which of that card's readings earned it, which is
    // always the cores because that is what the heaviest checkout is decided on.
    check("…and a flame on the session lights the reading it is about, not the leftovers' count",
          card.contains("marked && trend.metric == .cpu && trend.segment.level == .calm"))
    // And a session card whose project is heaviest on the leftovers is handed no mark of its own:
    // one comparison answers `.unclaimed`, so the card's own test is false by construction.
    check("…so the session's headline stays unmarked while its leftovers are flamed",
          SessionBoardGhosts.marked(
              heaviest: tally,
              among: [.init(key: "100", root: tally, cpuPercent: 5),
                      .init(key: tally, root: tally, cpuPercent: 200, unclaimed: true)])
              != .session("100"))

    // MARK: what the card draws about the leftovers

    /// The card's body alone, cut out the way the headline above is: this file draws several rows,
    /// and a question asked of the whole of it would be answered by any of them.
    let ghostBody = (ghost.components(separatedBy: "    var body: some View {")
        .dropFirst().first ?? "").components(separatedBy: "\n    }").first ?? ""
    check("the harness really cut out the card's body", ghostBody.contains("headline"))
    /// And the footnote's own body, cut out the same way: it draws a line and two kinds of row, and
    /// a question asked of the whole file would be answered by any of them.
    let footnoteBody = (footnote.components(separatedBy: "    var body: some View {")
        .dropFirst().first ?? "").components(separatedBy: "\n    }").first ?? ""
    check("the harness really cut out the footnote's body",
          footnoteBody.contains("reclaimRow(icon: \"eye\""))
    // THE STRAYS' OWN FIGURES, NEVER THE PROJECT'S TOTAL (`ProjectLoad.strayCpuPercent`): the total
    // is the sessions' cores plus these, so a checkout running a session at 300% and one abandoned
    // server at 20 drew 320% under "no session is running them" - true of the project, false of this
    // card, and counted a second time on the session card sitting immediately before it.
    check("the reading states what the leftovers are spending and nothing the sessions are",
          footnote.contains("project.strayCpuPercent.map")
              && footnote.contains("ProcessTree.memoryText(project.strayMemoryBytes)")
              && !footnote.contains("project.cpuPercent")
              && !footnote.contains("project.memoryBytes")
              && !ghost.contains("project.cpuPercent") && !ghost.contains("project.memoryBytes"))
    // AND A READING KEPT ONLY FOR ITS RECORD SAYS NOTHING ABOUT LEFTOVERS THAT ARE NO LONGER THERE:
    // no amber word calling for a look at something already dealt with, and no row of zeroes nobody
    // read - under a session card as well as on the card of a checkout whose sessions have ended.
    check("…and states neither the amber word nor a figure once nothing is left running",
          ghostHead.contains("if project.strayProcesses > 0 {")
              && footnoteBody.contains("if project.strayProcesses > 0 {"))
    // WHAT IS LEFT IN THAT STATE IS THE RECLAIM ROWS, which is what keeps the reading on the page at
    // all once the last stray of a checkout has been ended: the rows are outside that test.
    check("…while what this app did about it is drawn whether or not anything is still running",
          before("if project.strayProcesses > 0 {",
                 "ForEach(Self.watching(in: project.root)) { watch in", in: footnoteBody)
              && footnoteBody.contains("ForEach(Self.records(in: project.root)) { record in"))

    // Every word these cards added, in all four translations: the app ships five languages, and a
    // string that reaches somebody in English on a Japanese machine is a missing translation nobody
    // notices until they see it.
    let strings = ((try? Data(contentsOf: URL(fileURLWithPath:
        "Tally/Resources/Localizable.xcstrings")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["strings"]
        as? [String: Any] ?? [:]
    check("the string catalogue is readable from this suite", !strings.isEmpty)
    for key in ["leftovers", "leftover project", "leftover projects",
                "unknown project", "background jobs", "%@, no session is running them",
                // The mark's callout: two labels on its figures, and a heading over each of the
                // two lists under them.
                "CPU", "Memory", "Watching", "Handled"] {
        let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            ?? [:]
        check("\"\(key)\" is translated into every language Tally ships",
              AppLocaleSupported.allSatisfy { localizations[$0] != nil })
    }
    // THE SENTENCE TAKES THE COUNT AND THE COUNTED WORD COMES FROM THE PAIR THE CARDS ALREADY USE,
    // so a translator sees the sentence whole and the plural is still decided where the bundle is.
    check("…the sentence carrying the one placeholder the count is put into",
          "%@, no session is running them".components(separatedBy: "%@").count == 2
              && footnote.contains("L(project.strayProcesses == 1 ? \"proc\" : \"procs\")"))
    // AND NO NEW WORD WAS COINED FOR THE MARK'S CALLOUT. It opens with the very sentence the
    // project's own card leads with, out of the same catalogue entry, which is what keeps one
    // spelling of "3 procs" on this board.
    check("…and the callout opens with that same sentence rather than a string of its own",
          footnote.contains("String(format: L(\"%@, no session is running them\"),"
                            + " counted(project))")
              && footnote.contains("TallyTooltipBlock(title: sentence(project),"))
    // AND EVERY WORD IT ADDS IS A LABEL ON A FIGURE, in a column the reader takes in at a glance
    // rather than a paragraph they have to parse (`TallyTooltipRow`). An empty section is not drawn
    // at all: a machine watching nothing gets no heading over nothing.
    check("…the callout naming its figures and dropping the sections it has nothing for",
          footnote.contains("TallyTooltipRow(label, $0)")
              && footnote.contains("if !watched.isEmpty {") && footnote.contains("if !done.isEmpty {")
              && footnote.contains("TallyTooltipBlock(title: L(\"Watching\"),")
              && footnote.contains("TallyTooltipBlock(title: L(\"Handled\"),"))
    // A LISTENER GETS THE WHOLE CALLOUT, because the row it is drawn on is one accessibility element
    // and would otherwise swallow it: what a hover would have shown is appended to the row's own
    // label, from the same content, so the two cannot drift.
    check("…and what a hover would show is said to a reader who has no pointer",
          card.contains("SessionUnclaimedFootnote.callout($0).spoken")
              && card.contains(".accessibilityLabel([Self.spokenTrends(trends), leftoversSpoken]"))
    // The word the old section's amber was spent on is the word this reading's amber is spent on:
    // the reading somebody would act on, rather than a figure beside it. On the project's own card
    // it is that word; on a session card's row the whole mark is drawn in it, there being no room
    // for a word beside three readings.
    check("the leftovers say so in the colour the stray count used to be drawn in",
          ghost.contains("Text(L(\"leftovers\"))")
              && ghost.contains(".font(.caption2).foregroundStyle(TallyColor.warning)")
              && footnote.contains(".foregroundStyle(TallyColor.warning)"))
    // AND THE WORD IT SHIPPED WITH FOR A DAY IS GONE FROM EVERY SURFACE somebody reads, the summary
    // count included. `unclaimed` is a word about a CLAIM nobody on this page ever makes: what
    // these processes are is what a session left behind (Albert, 2026-09-03). The spelling survives
    // in this package's own type and case names on purpose - renaming those would be churn in every
    // file that draws one, and none of them reaches anybody reading the board - so what is asserted
    // is the catalogue lookups rather than the identifiers.
    // ASKED OF EVERY SOURCE THIS SUITE HAS OPEN, which is what the name claims and what the list
    // did not do: `card` and `state` are two more surfaces of this same page and were sitting in
    // this file unread by it (codex review of 85a6319).
    for source in [page, machine, ghost, footnote, session, card, state] {
        check("…and no surface of this page still looks the retired word up",
              !source.contains("L(\"unclaimed\")"))
    }
    check("…the count beside the board saying it in the same vocabulary its cards do",
          machine.contains("L(leftovers == 1 ? \"leftover project\"")
              && ((strings["unclaimed"] as? [String: Any]) == nil))
}
