import Foundation

// THE ORDER THE SESSION BOARD IS DRAWN IN, which is two rules over one sort:
//
//   1. THE SEATING (SessionRosterStore.seat): the state sort decides where the cards sit when a
//      surface opens the board, and from then on the board holds those seats. A card whose session
//      changes state, or whose neighbour ends, does not move. This is what makes the board something
//      a hand can learn: it was re-sorting itself twice a second before 2026-08-14.
//   2. THE ARRANGEMENT (Tally/Core/SessionBoardOrder.swift, SessionRosterStore.arranged): written in
//      project directories, replacing that seating outright until the user says otherwise.
//
// AND A SWITCH SAYS WHICH OF THEM IS GOVERNING (SettingsStore.sessionBoardSortsByState, 2026-08-15).
// On, rule 1 is asked again at every opening of the board instead of once per launch, and rule 2 is
// held back; off, the board holds its seats and the arrangement is applied over them. Moving a card
// turns the switch off, because the hand that arranges the board is the one that owns it. Nothing
// erases the arrangement in either direction: the switch is a changeover, not a reset.
//
// WHAT THE SWITCH IS NOT is a live sort (2026-08-17, owner's report). It re-seated on every scan,
// which the states themselves defeat: clicking a card wakes its session, so the board moved between
// one click and the next. `seatingOnOpen` is that rule now, and every case of it is stated below.
//
// AND "OPENED" MEANS THE PAGE, NOT THE WINDOW (2026-08-17, codex review of 7face21). Counting where
// the SURFACE appears left the board wrong both ways: a panel that had sat on Usage for an hour was
// flipped to Sessions and drew the order of an hour ago, while a surface open on some other page
// counted as a reader and froze the seats for a first look nobody had taken. Two counts now.
//
// Pure throughout, both rules: string algebra plus one stable sort, so every case can be stated
// here without an app around it. The things that are not pure - the board freezing while a card is
// in flight, the switch and what the drag does to it, and the roster holding its seating between
// scans - are asserted by reading the source, which is what every other suite in this family does
// with a rule that only exists inside a SwiftUI body or a live store.

func runSessionBoardOrderChecks() {
    let t0 = Date(timeIntervalSince1970: 1_786_571_200)

    let atlas = "/Users/u/code/atlas"
    let beacon = "/Users/u/code/beacon"
    let cinder = "/Users/u/code/cinder"
    let dune = "/Users/u/code/dune"

    /// One card: which session it is, what it is doing, where it runs, and how long that has been
    /// true (the state sort's own tie-break, so the fixtures can be aged apart deliberately).
    func row(_ id: String, _ state: SupervisedState, in directory: String?,
             age: TimeInterval = 0) -> SessionRosterStore.SessionRow {
        SessionRosterStore.SessionRow(
            id: id,
            record: SessionStateRecord(state: state.rawValue, since: t0.addingTimeInterval(age),
                                       updatedAt: t0, directory: directory))
    }

    // MARK: what the board does before anybody touches it

    // One scan, as the roster hands it over: ascending supervisor pid, whatever the states are.
    let scan = [row("11", .idle, in: atlas), row("12", .working, in: beacon),
                row("13", .blocked, in: cinder)]
    let board = SessionRosterStore.sorted(scan)
    check("the state sort puts what needs somebody first",
          board.map(\.id) == ["13", "12", "11"])

    // MARK: the seats the board takes at the first scan, and holds

    let seeded = SessionRosterStore.seat(scan, seating: nil)
    check("the first scan of a launch seats the board by state",
          seeded.rows.map(\.id) == ["13", "12", "11"] && seeded.seating == ["13", "12", "11"])

    // THE WHOLE POINT. Before this, a session going idle re-sorted the board under the pointer, and
    // no arrangement of cards could be learned because none of them stayed put.
    let moved = [row("11", .blocked, in: atlas),      // was idle, now asking for somebody
                 row("12", .idle, in: beacon),        // was working, now at rest
                 row("13", .working, in: cinder)]
    check("…and a session changing state after that does not move its card",
          SessionRosterStore.seat(moved, seating: seeded.seating).rows.map(\.id)
              == ["13", "12", "11"])
    check("…nor does it re-seat the board on any later scan",
          SessionRosterStore.seat(scan, seating: seeded.seating).seating == ["13", "12", "11"])

    // A card that appeared while the user was reading has to go somewhere it cannot displace what
    // they were looking at, and "waiting" is not an exception: the red dot says that, not the seat.
    let arrived = SessionRosterStore.seat(
        scan + [row("14", .blocked, in: dune), row("15", .idle, in: "/Users/u/code/elm")],
        seating: seeded.seating)
    check("a session that starts later joins at the end, in the order the scan hands it over",
          arrived.rows.map(\.id) == ["13", "12", "11", "14", "15"]
              && arrived.seating == ["13", "12", "11", "14", "15"])

    let ended = SessionRosterStore.seat([row("11", .idle, in: atlas),
                                         row("13", .blocked, in: cinder)],
                                        seating: seeded.seating)
    check("a session that ends leaves its seat and moves nobody else",
          ended.rows.map(\.id) == ["13", "11"] && ended.seating == ["13", "11"])

    // An empty board has no seats to protect, so the sessions that appear after one are sorted
    // rather than seated: an app started before any session still gets its first sort.
    let nothing = SessionRosterStore.seat([], seating: nil)
    check("a scan that finds nothing seats nobody",
          nothing.rows.isEmpty && nothing.seating == nil)
    check("…and the board that appears after it is sorted by state, not by the scan's order",
          SessionRosterStore.seat(scan, seating: nothing.seating).rows.map(\.id)
              == ["13", "12", "11"])
    check("…which is what the board's own way of asking again does too (`resortByState`)",
          SessionRosterStore.seat(moved, seating: nil).rows.map(\.id) == ["11", "13", "12"])

    // MARK: the switch, and the one moment it is asked

    // ON IS A MODE, NOT A PRESS: the same sort, asked again every time somebody opens the board, so
    // a session that started waiting an hour after the last opening is at the front of the board
    // that comes up - which a control that sorted once could only manage if it was pressed again at
    // that moment.
    check("the surface that opens the board takes the seats again from the states now",
          SessionRosterStore.seatingOnOpen(seeded.seating, viewers: 1, sortsByState: true) == nil)
    check("…which seats the board that opening draws from the states as they are then",
          SessionRosterStore.seat(moved, seating: SessionRosterStore.seatingOnOpen(
              seeded.seating, viewers: 1, sortsByState: true)).rows.map(\.id) == ["11", "13", "12"])
    // THE WHOLE OF 2026-08-17. The states go on moving while the board is up - clicking a card is
    // itself what wakes a session - and not one of those scans may move a card: the next card the
    // hand is going for has to still be where it was seen.
    check("…and every scan while it stays open holds those seats, whatever the states do",
          SessionRosterStore.seat(moved, seating: ["11", "13", "12"]).rows.map(\.id)
              == ["11", "13", "12"]
              && SessionRosterStore.seat(scan, seating: ["11", "13", "12"]).seating
                  == ["11", "13", "12"])
    // A SECOND HOST IS NOT AN OPENING. The popover, the pinned panel and the dashboard can be up at
    // once; one arriving beside another would re-seat the board under the hand already using it.
    check("…while a second surface joining one already open leaves the seats alone",
          SessionRosterStore.seatingOnOpen(seeded.seating, viewers: 2, sortsByState: true)
              == seeded.seating)
    // Off is the arrangement's own mode: the seats are the user's, and opening a board may not
    // take them back.
    check("…and with the switch off no opening re-seats anything",
          SessionRosterStore.seatingOnOpen(seeded.seating, viewers: 1, sortsByState: false)
              == seeded.seating
              && SessionRosterStore.seatingOnOpen(seeded.seating, viewers: 2, sortsByState: false)
                  == seeded.seating)
    // A board with nothing on it is nobody's arrangement, whatever it was handed.
    check("…and a scan that finds nothing seats nobody however it was seated before",
          SessionRosterStore.seat([], seating: seeded.seating).seating == nil)

    // The filter SELECTS, it never re-orders: a subset of a seated board is that board's order.
    check("narrowing the board to what is reporting leaves the seats it kept",
          SessionRosterStore.seat(scan, seating: seeded.seating).rows
              .filter { $0.id != "12" }.map(\.id) == ["13", "11"])
    // An empty arrangement IS the state sort, which is what makes the way back a plain erase.
    check("…and an arrangement nobody has made leaves that exactly as it was",
          SessionRosterStore.arranged(board, manualKeys: []).map(\.id) == ["13", "12", "11"]
              && SessionRosterStore.arranged(board, manualKeys: [""]).map(\.id)
                  == ["13", "12", "11"])
    check("…which is what the board asks before it draws its way back",
          !SessionBoardOrder.isManual([]) && !SessionBoardOrder.isManual([""])
              && SessionBoardOrder.isManual([atlas]))

    // MARK: what an arrangement does to it

    // OUTRIGHT, THE WAITING CARD INCLUDED. A blocked card already carries a red dot, its state in
    // words and its reason line; making its POSITION a fourth marker would mean the board could
    // re-seat the card under the pointer, which is not an arrangement at all.
    check("an arrangement replaces the state sort, the waiting card included",
          SessionRosterStore.arranged(board, manualKeys: [atlas, beacon, cinder]).map(\.id)
              == ["11", "12", "13"])

    let pair = SessionRosterStore.sorted([row("21", .idle, in: atlas),
                                          row("22", .blocked, in: atlas),
                                          row("23", .working, in: beacon)])
    check("two sessions of one project share a seat and keep the board's seating between them",
          SessionRosterStore.arranged(pair, manualKeys: [beacon, atlas]).map(\.id)
              == ["23", "22", "21"])

    let joined = SessionRosterStore.sorted([row("31", .blocked, in: cinder),
                                            row("32", .idle, in: atlas),
                                            row("33", .working, in: beacon)])
    // A session started in a checkout the arrangement has never seen has to appear SOMEWHERE, and
    // anywhere but the end is the board rearranging itself around a card nobody touched.
    check("a project nobody has arranged sits last, in the order the board had it",
          SessionRosterStore.arranged(joined, manualKeys: [atlas]).map(\.id)
              == ["32", "31", "33"])

    // MARK: the card there is nothing to remember about

    let nameless = SessionRosterStore.SessionRow(id: "40", record: nil,
                                                 session: SessionSidecar(updatedAt: t0))
    check("a session that has published no directory has nothing to be arranged by",
          SessionRosterStore.orderKey(nameless) == nil
              && SessionRosterStore.orderKey(row("41", .idle, in: "   ")) == nil
              && SessionRosterStore.orderKey(row("42", .idle, in: atlas)) == atlas)
    check("…so it sits with the unarranged, at the end",
          SessionRosterStore.arranged([row("43", .idle, in: nil), row("44", .idle, in: atlas)],
                                      manualKeys: [atlas]).map(\.id) == ["44", "43"])

    // MARK: one card dropped on another

    let three = [atlas, beacon, cinder]
    // PAST THE TARGET WHEN MOVING FORWARD, BEFORE IT WHEN MOVING BACKWARD: inserting AT the
    // target's index would make a forward drop onto the very next card a no-op.
    check("a card dropped forward lands past the one it was dropped on",
          SessionBoardOrder.manualOrder(moving: atlas, onto: beacon, listedKeys: three,
                                        boardKeys: three, manualKeys: []) == [beacon, atlas, cinder])
    check("…and dropped backward it lands in front of it",
          SessionBoardOrder.manualOrder(moving: cinder, onto: atlas, listedKeys: three,
                                        boardKeys: three, manualKeys: []) == [cinder, atlas, beacon])
    // THE FIRST DRAG STARTS FROM WHAT IS ON SCREEN, which is the state sort: the card in the hand
    // moves and nothing else does.
    check("the first drag arranges the board that was being looked at",
          SessionBoardOrder.manualOrder(moving: cinder, onto: beacon,
                                        listedKeys: board.compactMap(SessionRosterStore.orderKey),
                                        boardKeys: board.compactMap(SessionRosterStore.orderKey),
                                        manualKeys: []) == [beacon, cinder, atlas])
    check("dropping a card onto its own project is not a move",
          SessionBoardOrder.manualOrder(moving: atlas, onto: atlas, listedKeys: three,
                                        boardKeys: three, manualKeys: three) == nil)
    check("…and neither is a target the page is not showing",
          SessionBoardOrder.manualOrder(moving: atlas, onto: dune, listedKeys: three,
                                        boardKeys: three, manualKeys: three) == nil)

    // MARK: the parts of the board the drag could not see

    // The filter is holding beacon back. A drag among what is left says nothing about where beacon
    // belongs, so beacon must come back to the seat it had.
    check("a drag inside the filtered board is written back into the whole of it",
          SessionBoardOrder.manualOrder(moving: cinder, onto: atlas, listedKeys: [atlas, cinder],
                                        boardKeys: [atlas, beacon, cinder],
                                        manualKeys: [atlas, beacon, cinder])
              == [cinder, beacon, atlas])
    // Keyed by the directory precisely so this holds: the sessions end, the arrangement does not.
    check("a project whose sessions have all ended keeps its place",
          SessionBoardOrder.manualOrder(moving: atlas, onto: cinder, listedKeys: [atlas, cinder],
                                        boardKeys: [atlas, cinder],
                                        manualKeys: [atlas, beacon, cinder])
              == [cinder, beacon, atlas])
    check("a project seen for the first time joins at the end rather than in the middle",
          SessionBoardOrder.manualOrder(moving: beacon, onto: atlas,
                                        listedKeys: [atlas, beacon, dune],
                                        boardKeys: [atlas, beacon, dune],
                                        manualKeys: [atlas, beacon]) == [beacon, atlas, dune])
    // A project that joined after the page opened sits last on screen, and the saved order puts it first:
    // dragging it to the front gives the saved order back, which is still a move the rows must make.
    check("a project that joined late dragged back to its saved seat still moves",
          SessionBoardOrder.manualOrder(moving: cinder, onto: atlas, listedKeys: three, boardKeys: three,
                                        manualKeys: [cinder, atlas, beacon]) == [cinder, atlas, beacon])
    check("one seat per project, first mention winning",
          SessionBoardOrder.ranking([atlas, beacon, atlas]) == [atlas: 0, beacon: 1])

    // MARK: the first drag while the switch is on

    // WHAT IS ON SCREEN IS THE BASELINE, because the arrangement on disk is governing nothing while
    // the switch is on (`sessionsPage` holds it back). The board is seated [dune, cinder, atlas,
    // beacon] by state, the filter is hiding dune, and a remembered [atlas, beacon, cinder, dune] is
    // still on disk from before the switch was ever turned on. Dragging cinder past atlas must move
    // those two and nothing else.
    let liveBoard = [dune, cinder, atlas, beacon]
    let stale = [atlas, beacon, cinder, dune]
    // The baseline the gesture hands over while the switch is on: the board first, the remembered
    // keys behind it (`sessionsDragBaseline`).
    let onBaseline = liveBoard + stale
    check("a first drag under the switch is written from the board that is on screen",
          SessionBoardOrder.manualOrder(moving: cinder, onto: atlas,
                                        listedKeys: [cinder, atlas, beacon],
                                        boardKeys: liveBoard, manualKeys: onBaseline)
              == [dune, atlas, cinder, beacon])
    // THE CARD THE FILTER IS HIDING MUST NOT MOVE. Written from the remembered order instead, dune
    // went from the head of the board to its tail without being touched, mentioned or seen.
    check("…so a card the filter is hiding keeps its place instead of being flung to the end",
          SessionBoardOrder.manualOrder(moving: cinder, onto: atlas,
                                        listedKeys: [cinder, atlas, beacon],
                                        boardKeys: liveBoard, manualKeys: onBaseline)?.first == dune
              && SessionBoardOrder.manualOrder(moving: cinder, onto: atlas,
                                               listedKeys: [cinder, atlas, beacon],
                                               boardKeys: liveBoard,
                                               manualKeys: stale) == [atlas, cinder, beacon, dune])
    // The remembered keys are carried along rather than dropped: a project whose sessions have all
    // ended is on nobody's board, cannot jump anywhere, and is exactly what keying the arrangement
    // by directory is for - it queues behind the live board and finds its seat when it comes back.
    check("…while a project that has ended keeps a seat behind the board",
          SessionBoardOrder.manualOrder(moving: cinder, onto: atlas, listedKeys: [cinder, atlas],
                                        boardKeys: [cinder, atlas],
                                        manualKeys: [cinder, atlas] + [beacon, atlas, cinder])
              == [atlas, cinder, beacon])

    // MARK: what survives a restart

    let suite = "tally-sessionboard-\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        check("a scratch defaults suite is available to round-trip through", false)
        return
    }
    check("a board nobody has arranged reads back as unarranged",
          SessionBoardOrder.load(from: defaults).isEmpty)
    SessionBoardOrder.save([cinder, atlas], to: defaults)
    check("an arrangement survives the trip through the user's defaults",
          SessionBoardOrder.load(from: defaults) == [cinder, atlas])
    SessionBoardOrder.save([], to: defaults)
    check("…and clearing it reads back as the state sort again",
          SessionBoardOrder.load(from: defaults).isEmpty
              && !SessionBoardOrder.isManual(SessionBoardOrder.load(from: defaults)))
    defaults.set([atlas, "", atlas, beacon], forKey: SessionBoardOrder.defaultsKey)
    check("a value edited by hand still yields one seat per project and nothing blank",
          SessionBoardOrder.load(from: defaults) == [atlas, beacon])
    // Reading and writing are a file apart in SettingsStore (its init and a property observer),
    // which is the shape a silent rename drifts through: saved under one key, loaded from another,
    // and every arrangement forgotten on every launch.
    check("the arrangement is remembered under the key it has always been remembered under",
          SessionBoardOrder.defaultsKey == "sessionBoardOrder")
    UserDefaults.standard.removePersistentDomain(forName: suite)
    // removePersistentDomain only clears cfprefsd's in-memory copy, and its own write-behind
    // to disk is asynchronous, so a deleted file can be recreated moments later as a 42-byte
    // empty dict. Force that pending write to land now, then remove the stub it lands as.
    defaults.synchronize()
    try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/Library/Preferences/\(suite).plist")

    // MARK: the parts that only exist inside a view

    let boardSource = (try? String(contentsOfFile: "Tally/Views/SessionBoardView.swift",
                                   encoding: .utf8)) ?? ""
    let tableSource = (try? String(contentsOfFile: "Tally/Views/SessionTableView.swift",
                                   encoding: .utf8)) ?? ""
    let reorderSource = (try? String(contentsOfFile: "Tally/Views/SessionTableReorder.swift",
                                     encoding: .utf8)) ?? ""
    let settingsSource = (try? String(contentsOfFile: "Tally/Stores/SettingsStore.swift",
                                      encoding: .utf8)) ?? ""
    let rosterSource = (try? String(contentsOfFile: "Tally/Stores/SessionRosterStore.swift",
                                    encoding: .utf8)) ?? ""
    // Where the roster is handed its reading of the switch, which is the one place the setting and
    // the store meet.
    let statusSource = (try? String(contentsOfFile: "Tally/MenuBar/StatusItemController.swift",
                                    encoding: .utf8)) ?? ""
    // The surface every host draws, which is where the OTHER count is taken (the scanning one).
    let rootSource = (try? String(contentsOfFile: "Tally/Views/PopoverRootView.swift",
                                  encoding: .utf8)) ?? ""
    check("the seven sources this suite reads are readable",
          !boardSource.isEmpty && !tableSource.isEmpty && !reorderSource.isEmpty && !settingsSource.isEmpty
              && !rosterSource.isEmpty && !statusSource.isEmpty && !rootSource.isEmpty)
    // THE SCAN CANNOT MOVE THE ROW UNDER THE POINTER. The table is drawn from the seats Rust keeps
    // (`session_panel_build`: a window that ended stays in its seat, marked gone; a new project goes to
    // the end), so the card board's frozen membership and its "scan that loses the carried session"
    // rule retired with it. What is pinned instead is that the order comes from one place per switch
    // state: Rust, told the switch.
    check("the table's order is Rust's, told the switch, and the rows cannot be dragged while it is on",
          tableSource.contains("model.table(quotas: sessionQuotas, sortByState: sorted)")
              && tableSource.contains("let sorted = settings.sessionBoardSortsByState")
              && tableSource.contains("draggable: !sorted")
              && reorderSource.contains("guard enabled else { return }"))
    // SORTING BY STATUS IS A MODE, AND A MODE HAS TO BE READABLE IN BOTH OF ITS STATES: the control
    // is drawn whatever order the table is in.
    check("the control is a switch, drawn whatever order the table is in",
          tableSource.contains("            sessionsSortByStateToggle\n")
              && tableSource.contains(".toggleStyle(.switch)"))
    check("…and turning it on takes the seats again from the states now",
          tableSource.contains("settings.sessionBoardSortsByState = on")
              && tableSource.contains("if on { SessionRosterStore.shared.resortByState() }")
              && rosterSource.contains("seating = nil"))
    // A READING RATHER THAN A COPY. Two answers to "which order is this board in" is two places for
    // it to be wrong, and the store is compiled into this harness with no settings around it.
    check("the roster reads the switch when a board opens and keeps no copy of it",
          rosterSource.contains("var sortsByState: () -> Bool = { false }")
              && rosterSource.contains("sortsByState: sortsByState())")
              && statusSource.contains(
                  "sortsByState = { SettingsStore.shared.sessionBoardSortsByState }"))
    // Retired with the card board: the page holding the arrangement back (Rust sorts a copy and the
    // saved order is untouched), the drag turning the switch off (a drag cannot start while it is on)
    // and the drag's baseline from the board on screen (same reason).
    check("the drag never writes the arrangement while the switch is on, and the sort never erases it",
          reorderSource.contains("guard enabled else { return }")
              && !reorderSource.contains("sessionBoardSortsByState"))
    // NOTHING IS ERASED IN EITHER DIRECTION: the arrangement is what turning the switch off comes
    // back to, so an app that forgot it would owe the user a hand-built order they never asked to
    // rebuild. The old control's erase is gone, at the store and at the call site both.
    check("nothing about the switch forgets what the hand arranged",
          !settingsSource.contains("func sortSessionBoardByState")
              && !settingsSource.contains("sessionBoardOrder = []")
              && !tableSource.contains("sortSessionBoardByState"))
    // NEVER CHOSEN IS READ OFF THE BOARD ITSELF: a machine carrying an arrangement was dragged by
    // hand while this was a button, and the first launch after the update must not sort over it.
    check("a board that was never switched starts on unless it has an arrangement to honour",
          settingsSource.contains("defaults.object(forKey: \"sessionBoardSortsByState\") as? Bool")
              && settingsSource.contains("?? arrangement.isEmpty")
              && settingsSource.contains(
                  "UserDefaults.standard.set(sessionBoardSortsByState, forKey: \"sessionBoardSortsByState\")"))
    // The seating is the store's alone: a second holder of it (the view, the settings) would be a
    // second answer to where a card sits, and the freeze is exactly one answer held over time.
    //
    // AND THE SCAN MAY NOT ASK THE SWITCH, which is why the bodies are read apart rather than
    // the file searched whole: the pure rule above can be perfect while a scan that consults the
    // setting puts the live sort straight back, and a file-wide search cannot tell the difference
    // (the store says the word `sortsByState` in three other places on purpose).
    func body(of function: String) -> String {
        rosterSource.components(separatedBy: "func \(function)() {").last?
            .components(separatedBy: "\n    }").first ?? ""
    }
    // The scan's IO runs off the main thread now (SessionRosterScan.swift); what hands the seats
    // over is `publish`, which is where the held seating is read.
    let scanBody = rosterSource.components(separatedBy: "func publish(_ scanned: [SessionRow]) {").last?
        .components(separatedBy: "\n    }").first ?? ""
    let scanSource = (try? String(contentsOfFile: "Tally/Stores/SessionRosterScan.swift",
                                  encoding: .utf8)) ?? ""
    let surfaceBody = body(of: "beginViewing")
    let openingBody = body(of: "beginViewingBoard")
    check("the three bodies this suite reads apart are found",
          scanBody.contains("DemoUsage.sessions(scanned)") && surfaceBody.contains("surfaces += 1")
              && openingBody.contains("boardViewers += 1"))
    // WHAT THE SCAN HANDS THE SEATS is the scan itself, through one named step: a capture lays its
    // fixture cards over the rows before anything is seated (`DemoUsage.sessions`, pinned in
    // demoboardchecks.swift, and empty on every ordinary launch). What is asserted here is the
    // seating half - the rows come from the live scan, and the seats handed in are the held ones.
    check("the roster holds its seating between scans and never re-seats on one",
          rosterSource.contains("private var seating: [String]?")
              && scanSource.contains("liveSessionStates().map(row)")
              && scanBody.contains("Self.seat(fixtured, seating: self.seating)")
              && !scanBody.contains("sortsByState") && !scanSource.contains("sortsByState"))
    // And the one place it IS asked, counted after the arrival so the second host reads as a 2.
    check("…and the surface that opens the board is the one thing that asks the states again",
          openingBody.contains("Self.seatingOnOpen(seating, viewers: boardViewers,")
              && openingBody.contains("sortsByState: sortsByState())")
              && rosterSource.contains("viewers == 1 && sortsByState ? nil : seating"))
    // A WINDOW OPENING IS NOT SOMEBODY READING THE BOARD: a surface that appears on the Usage tab
    // must leave the seats as it found them, and keep only the count the scan's slow beat is held by.
    check("…and a surface merely appearing asks them nothing",
          !["seatingOnOpen", "sortsByState", "boardViewers"].contains { surfaceBody.contains($0) }
              && rosterSource.contains("private var surfaces = 0")
              && rosterSource.contains("private var boardViewers = 0")
              && body(of: "endViewing").contains("guard surfaces == 0 else { return }")
              && body(of: "endViewingBoard").contains("boardViewers = max(0, boardViewers - 1)"))
    // B-879 #120: the 2 s beat belongs to the board; any other page scans every 10 s and on the knock.
    let beatBody = body(of: "retime")
    check("the roster scans every 2 s only while a surface shows the board",
          rosterSource.contains("static let boardInterval: TimeInterval = 2")
              && rosterSource.contains("static let surfaceInterval: TimeInterval = 10")
              && beatBody.contains("} else if boardViewers > 0 {\n            wanted = Self.boardInterval")
              && beatBody.contains("} else {\n            wanted = Self.surfaceInterval")
              && surfaceBody.contains("retime()") && !surfaceBody.contains("Timer(timeInterval:")
              && openingBody.contains("retime()")
              && body(of: "endViewing").contains("retime()")
              && body(of: "endViewingBoard").contains("retime()"))
    // WHERE EACH COUNT IS TAKEN, read from both files: the defect this replaced was a call site one
    // level too high, not anything wrong with the rule it was calling.
    check("the board is opened by the page that shows it, not by the window around it",
          boardSource.contains(".onAppear { SessionRosterStore.shared.beginViewingBoard() }")
              && boardSource.contains(".onDisappear { SessionRosterStore.shared.endViewingBoard() }")
              && !boardSource.contains("SessionRosterStore.shared.beginViewing()")
              && rootSource.contains(".onAppear { SessionRosterStore.shared.beginViewing() }")
              && rootSource.contains(".onDisappear { SessionRosterStore.shared.endViewing() }")
              && !rootSource.contains("beginViewingBoard"))
    check("the arrangement is saved and loaded through the one file that spells its key",
          settingsSource.contains("SessionBoardOrder.save(sessionBoardOrder, to: .standard)")
              && settingsSource.contains("let arrangement = SessionBoardOrder.load(from: defaults)")
              && settingsSource.contains("sessionBoardOrder = arrangement"))
    // THE DRAG LIVES ON THE TABLE'S ROWS (SessionTableReorder.swift): the cards' grid and its frozen
    // membership are gone. The rows are the seats Rust keeps, so a scan cannot re-seat the row under the
    // hand, and nothing has to be frozen; the lift is put down when the drag ends or is cancelled.
    check("the drag lives on the rows and lets go on the drop",
          tableSource.contains(".highPriorityGesture(sessionsReorderGesture(table, enabled: draggable))")
              && reorderSource.contains(".onEnded { _ in sessionLift = nil }")
              && tableSource.contains(".onChange(of: isSessionDragActive) { _, active in if !active { sessionLift = nil } }"))
    check("…and a row moves by the directory it is arranged by, through the one function that orders projects",
          reorderSource.contains("SessionBoardOrder.manualOrder(")
              && reorderSource.contains("SessionRosterStore.shared.panelModel.reorder(next)"))
    // The key is the directory as Rust holds it: the saved order is matched against that very string.
    check("a directory is the row's key as it is written, and only a blank one has none",
          reorderSource.contains("directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : directory")
              && !reorderSource.contains("return trimmed.isEmpty ? nil : trimmed"))
    let cardSource = ["Tally/Views/SessionTableCell.swift", "Tally/Views/SessionTableView.swift"]
        .map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "" }
        .joined(separator: "\n")
    let accountCardSource = ["Tally/Views/AccountCardView.swift", "Tally/Views/CardReorder.swift"]
        .map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "" }
        .joined(separator: "\n")
    check("the two sources this suite compares are readable",
          !cardSource.isEmpty && !accountCardSource.isEmpty)
    for shared in ["Image(systemName: \"line.3.horizontal\")", "L(\"Drag to reorder\")"] {
        check("the table row's grip states `\(shared)` exactly as the account card does",
              cardSource.contains(shared) && accountCardSource.contains(shared))
    }
    // Retired with the card: the grip's brightening on hover and in the lifted copy (a row has one
    // resting brightness), and the per-card hover state that fed it.
    let cardCode = cardSource.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
        .joined(separator: "\n")
    check("a cell tells VoiceOver what a click does without an NSToolTip to say it",
          cardCode.contains(
              ".accessibilityHint(Text(L(\"Click to bring its terminal to the front\")))")
              && !cardCode.contains(".help("))
    check("…and answers one hover, which says what the card's three hovers (the wait, the update, the pin) said",
          cardCode.components(separatedBy: ".tallyTooltip(").count - 1 == 2
              && cardCode.contains(".tallyTooltip(hover)")
              && cardCode.contains("row.pinScope.map { \"\\(sessionPinMark)\\(L(sessionPinScopeWord($0)))\" }"))
    check("only a row there is something to arrange by carries a grip and a gesture",
          cardSource.contains("if key != nil {")
              && cardSource.contains("let key = draggable ? row.directory.flatMap(SessionTableReorder.key) : nil"))
}
