import Foundation

// THE MERGED SESSIONS PAGE'S APP SIDE: what the scan hands Rust, when a scan's panel is still the
// page's, and what a jump may clear. Grouping, order and the unseen rule are Rust's and are locked in
// rust/crates/session-send/tests/panel.rs and the ffi crate's own tests; what is asserted here is only
// that the facts cross and that the answers are used the way they were meant to be.
//
// REAL FFI, NO REAL WINDOWS: every ledger is written into a scratch folder through the Rust writer,
// every supervisor pid is one nobody is running (or this process's own, for the generation read), and
// nothing here is typed into or jumped to.

@MainActor
func runSessionPanelChecks() {
    let t0 = Date(timeIntervalSince1970: 1_786_525_200)   // 2026-08-12T09:00:00Z
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-sessionpanel-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    func record(_ state: String, directory: String = "/tmp/panelchecks/app") -> SessionStateRecord {
        SessionStateRecord(state: state, since: t0, updatedAt: t0, reason: "Allow this edit?",
                           noticeType: "permission_prompt", quiet: false, accountID: "claude:.claude5",
                           directory: directory, project: "app", worktree: nil, model: "opus", childPid: nil)
    }
    func row(_ pid: String, _ state: String) -> SessionRosterStore.SessionRow {
        SessionRosterStore.SessionRow(id: pid, record: record(state), session: nil,
                                      cwd: "/tmp/panelchecks/app", child: nil)
    }
    func request(_ model: SessionPanelModel) -> SessionPanelRequest {
        model.request() ?? SessionPanelRequest(epoch: -1, seats: [], query: "", savedOrder: [])
    }
    func result(_ epoch: Int) -> SessionPanelResult {
        SessionPanelResult(epoch: epoch, panel: sessionPanelDemo(seats: [], query: ""), supervisors: [])
    }
    func commitTurn(_ pid: UInt32, _ start: String) {
        let end = FfiTurnEnd(conversationId: "c", turnId: "t1", at: "2026-08-12T09:00:01.000Z", outcome: "completed")
        check("panel: the ledger fixture was written",
              claudeTurnProgressCommit(stateDir: dir.path, supervisorPid: pid, supervisorStart: start, ends: [end]))
    }

    // MARK: the seats live and die with the page

    let model = SessionPanelModel()
    check("panel: nothing is built while no page is open", model.request() == nil)
    model.open()
    let first = request(model)
    check("panel: the first open starts from no seats", first.seats.isEmpty && first.epoch == model.epoch)
    check("panel: a scan taken for the open page is kept, seats and all",
          model.accept(result(first.epoch)) && model.panel != nil && !model.seats.isEmpty)
    let seated = model.seats.map(\.name)

    // A SECOND HOST arriving while one is up changes nothing: the seats and the epoch stay.
    let inFlight = request(model)
    model.open()
    check("panel: a second host opening keeps the seats", model.seats.map(\.name) == seated && model.epoch == inFlight.epoch)
    check("panel: …and a scan already in flight is still the page's", model.accept(result(inFlight.epoch)))
    model.close()
    check("panel: one host closing leaves the page and its seats", model.isOpen && model.seats.map(\.name) == seated)

    // A SCAN THAT BEGAN BEFORE THE LAST HOST LEFT AND THE NEXT ARRIVED must not hand its old seats back.
    let beforeReopen = request(model)
    model.close()
    check("panel: the last host closing drops the seats", !model.isOpen && model.seats.isEmpty)
    check("panel: a result that lands with the page shut is dropped", !model.accept(result(beforeReopen.epoch)))
    model.open()
    check("panel: a scan begun before the reopen is dropped, not seated",
          !model.accept(result(beforeReopen.epoch)) && model.seats.isEmpty)
    check("panel: the first scan after the reopen is kept", model.accept(result(request(model).epoch)))

    // MARK: the table on screen belongs to one scan, and a drag or a reopen outlives an older one

    func rowIn(_ pid: String, _ directory: String) -> SessionRosterStore.SessionRow {
        SessionRosterStore.SessionRow(id: pid, record: record("idle", directory: directory), session: nil,
                                      cwd: directory, child: nil)
    }
    let two = [rowIn("90001", "/tmp/panelchecks/a"), rowIn("90002", "/tmp/panelchecks/b")]
    let reorder = ["/tmp/panelchecks/b", "/tmp/panelchecks/a"]
    let reversed: [String?] = reorder
    func scanned(_ rows: [SessionRosterStore.SessionRow], _ request: SessionPanelRequest) -> SessionPanelResult {
        SessionPanelResult.build(rows, request, stateDir: dir)
    }
    let drag = SessionPanelModel()
    drag.open()
    check("drag: the first scan seats a before b", drag.accept(scanned(two, request(drag)))
              && drag.panel?.rows.map(\.directory) == ["/tmp/panelchecks/a", "/tmp/panelchecks/b"])
    let began = request(drag)   // a scan already running when the hand moves b above a
    drag.reorder(reorder)
    check("drag: the rows move at once", drag.panel?.rows.map(\.directory) == reversed)
    check("drag: the scan that began before it is dropped and puts nothing back",
          !drag.accept(scanned(two, began)) && drag.panel?.rows.map(\.directory) == reversed
              && drag.seats.map(\.directory) == reversed)
    check("drag: the next scan starts from the new seats and keeps them",
          drag.accept(scanned(two, request(drag))) && drag.panel?.rows.map(\.directory) == reversed
              && drag.seats.map(\.directory) == reversed)

    let again = SessionPanelModel()
    again.open()
    check("reopen: a scan is taken", again.accept(scanned(two, request(again))) && again.table(quotas: [], sortByState: false) != nil)
    again.open()
    check("reopen: a second host joining keeps the table", again.panel != nil && !again.sources.isEmpty)
    again.close()
    again.close()
    again.open()
    check("reopen: the page comes back with no table and no rows to click, until a scan of its own lands",
          again.panel == nil && again.table(quotas: [], sortByState: false) == nil && again.sources.isEmpty)
    check("reopen: the skeleton is as tall as the last table (3 rows at least)",
          again.skeletonRows == 3 && { () -> Bool in
              let wide = SessionPanelModel()
              wide.open()
              wide.accept(scanned((1...5).map { rowIn("9100\($0)", "/tmp/panelchecks/p\($0)") }, request(wide)))
              wide.close()
              wide.open()
              return wide.panel == nil && wide.skeletonRows == 5
          }())
    // A drag, then the page shut and opened again, then the scan that began before both lands.
    let late = SessionPanelModel()
    late.open()
    late.accept(scanned(two, request(late)))
    let beforeAll = request(late)
    late.reorder(reorder)
    late.close()
    late.open()
    check("reopen: an answer older than the drag and the reopen is dropped, the page keeps its skeleton",
          !late.accept(scanned(two, beforeAll)) && late.panel == nil)

    // MARK: a window whose state and context are not written yet is placed by its account file

    let acctDir = dir.appendingPathComponent("accounts")
    try? FileManager.default.createDirectory(at: acctDir, withIntermediateDirectories: true)
    try? "claude:.claude5\n".write(to: supervisorAccountFile(pid: "90010", dir: acctDir), atomically: true, encoding: .utf8)
    try? "codex:.codex1\n".write(to: supervisorAccountFile(pid: "90011", dir: acctDir), atomically: true, encoding: .utf8)
    let fresh = SessionRosterStore.row(LiveSessionState(supervisorPid: 90010, record: nil), dir: acctDir)
    check("account: a window with no state and no context takes its provider from <pid>.account",
          fresh.providerID == "claude" && fresh.accountID == "claude:.claude5")
    let placed = SessionPanelResult.build([fresh], SessionPanelRequest(epoch: 1, seats: [], query: "", savedOrder: []), stateDir: dir)
    check("account: …and Rust places it in a column at once, not in the unconfirmed count",
          placed.panel.unconfirmed == 0 && placed.panel.windows == 1)
    let told = SessionRosterStore.row(LiveSessionState(supervisorPid: 90011, record: record("idle")), dir: acctDir)
    check("account: the state record's own account wins over the file", told.accountID == "claude:.claude5" && told.account == nil)
    var both = row("90012", "idle")
    both.account = "codex:.codex1"
    check("account: the state record wins over the file on a row that has both", both.accountID == "claude:.claude5")

    let none = SessionRosterStore.SessionRow(id: "90020", record: nil, session: nil, cwd: "/tmp/panelchecks/none", child: nil)
    let unknown = SessionPanelModel()
    check("empty: before any scan the page does not claim nothing runs", !unknown.nothingRunning)
    unknown.open()
    check("empty: …nor with the page open and no scan back yet", !unknown.nothingRunning)
    unknown.accept(scanned([none], request(unknown)))
    check("empty: a window nothing could place is counted and is not 'nothing running'",
          unknown.unplaced == 1 && !unknown.nothingRunning)
    unknown.accept(scanned([], request(unknown)))
    check("empty: a scan that found no window at all is", unknown.unplaced == 0 && unknown.nothingRunning)

    // MARK: the outside windows come slowly

    let census = SessionPanelModel()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    check("externals: no census for a page nobody opened", !census.beginExternals(now: now))
    census.open()
    check("externals: the first one starts at once, and only one at a time",
          census.beginExternals(now: now) && !census.beginExternals(now: now))
    census.finishExternals(.scanned(windows: []), now: now)
    check("externals: a census that found none is an answer, not 'not scanned'",
          { if case .scanned(let found) = census.externals { return found.isEmpty } else { return false } }())
    check("externals: not again inside the interval",
          !census.beginExternals(now: now.addingTimeInterval(SessionPanelModel.externalsInterval - 1)))
    census.requestFresh()
    check("externals: the reload button asks for a new one inside the interval",
          census.beginExternals(now: now.addingTimeInterval(1)))
    census.finishExternals(.notScanned, now: now)
    check("externals: and the interval ends by itself",
          census.beginExternals(now: now.addingTimeInterval(SessionPanelModel.externalsInterval)))

    // MARK: a click is named when it happens, and only a focused jump clears the unseen turn

    let pid: UInt32 = 77_001
    let owner = "1796648400000000"
    let ghost = "1796648400000009"   // the same pid, a later process
    commitTurn(pid, owner)
    func unseen(startedAt: String) -> Int {
        let scan = FfiPanelScanRow(
            candidate: FfiSendCandidate(address: nil, pid: nil, supervisorPid: pid, directory: "/tmp/panelchecks/app",
                                        provider: "claude", state: "idle", supervisorStart: startedAt, bindingId: nil),
            account: nil, since: nil, reason: nil)
        return sessionPanelBuild(scan: [scan], stateDir: dir.path, savedOrder: [], seats: [], query: "").unseen.count
    }
    check("mark: a finished turn nobody looked at is unseen for its own generation", unseen(startedAt: owner) == 1)
    check("mark: …and not for a later process that reuses the pid", unseen(startedAt: ghost) == 0)

    let window = SessionSeenMark.Window(pid: Int32(pid), start: Int64(owner)!)
    let same: (Int32) -> Int64? = { _ in Int64(owner) }
    check("mark: a jump that only reached the terminal app clears nothing",
          !SessionSeenMark.mark(after: .fallback, window, dir: dir, generation: same) && unseen(startedAt: owner) == 1)
    check("mark: a jump that failed clears nothing",
          !SessionSeenMark.mark(after: .failed, window, dir: dir, generation: same) && unseen(startedAt: owner) == 1)
    check("mark: a window that is a different process by the time the jump ends is not marked",
          !SessionSeenMark.mark(after: .focused, window, dir: dir, generation: { _ in Int64(ghost) }) && unseen(startedAt: owner) == 1)
    var written: [SessionSeenMark.Window] = []
    check("mark: no window captured, nothing written",
          !SessionSeenMark.mark(after: .focused, nil, dir: dir, generation: same, write: { _, w in written.append(w); return true })
              && written.isEmpty)
    let stale = SessionSeenMark.Window(pid: Int32(pid), start: Int64(ghost)!)
    check("mark: a captured start the ledger does not belong to is refused by Rust as well",
          !SessionSeenMark.mark(after: .focused, stale, dir: dir, generation: { _ in Int64(ghost) }) && unseen(startedAt: owner) == 1)
    check("mark: a focused jump to the same window clears its turn, read back from Rust",
          SessionSeenMark.mark(after: .focused, window, dir: dir, generation: same) && unseen(startedAt: owner) == 0)
    check("mark: the click's window is the pid and start read then",
          SessionSeenMark.capture(row("123", "idle"), generation: { $0 == 123 ? 456 : nil }) == .init(pid: 123, start: 456)
              && SessionSeenMark.capture(row("not-a-pid", "idle"), generation: { _ in 1 }) == nil
              && SessionSeenMark.capture(row("123", "idle"), generation: { _ in nil }) == nil)

    // MARK: how far a jump got

    check("jump: the device and the session's own mark are the session's surface",
          TerminalJump.outcome(of: .tty) == .focused && TerminalJump.outcome(of: .nonce) == .focused)
    check("jump: the first surface in the checkout is only nearby", TerminalJump.outcome(of: .directory) == .fallback)
    // THE TITLE WRITE CANNOT BE DRIVEN WITHOUT A GHOSTTY (a script to an app that is not running launches
    // it), so its gate is read off the source, as the rest of this family reads the live flow.
    let script = (try? String(contentsOfFile: "Tally/Core/TerminalJumpScript.swift", encoding: .utf8)) ?? ""
    let jumpSource = (try? String(contentsOfFile: "Tally/Core/TerminalJump.swift", encoding: .utf8)) ?? ""
    let cardSource = (try? String(contentsOfFile: "Tally/Views/SessionTableCell.swift", encoding: .utf8)) ?? ""
    check("jump: no title is written unless the caller allowed the marked pass",
          script.contains("allowMark && shouldMark(device: device, tty: tty, inFlight: inFlight)"))
    check("jump: the table cell's click is the path that allows it",
          jumpSource.contains("allowMark: Bool = false) async -> Outcome")
              && jumpSource.contains("from: handover, allowMark: true) != .failed")
              && cardSource.contains("allowMark: true)") && cardSource.contains("SessionSeenMark.mark(after: outcome, seat)"))

    // MARK: what the scan hands Rust, with this process standing in for a supervisor

    let me = Int32(getpid())
    guard let mine = SessionMonitoring.generation(me) else {
        check("scan: this process's start time is readable", false)
        return
    }
    commitTurn(UInt32(me), String(mine))
    let built = SessionPanelResult.build([row(String(me), "idle")],
                                         SessionPanelRequest(epoch: 5, seats: [], query: "", savedOrder: []), stateDir: dir)
    check("scan: the supervisor's generation crosses, so its own ledger is read (unseen)",
          built.epoch == 5 && built.panel.unseen.count == 1 && built.panel.unseen[0].project == "app")
    check("scan: the census is handed the supervisor with its start",
          built.supervisors.map(\.pid) == [UInt32(me)] && built.supervisors.map(\.startUs) == [mine])
    // THE CLICK'S ROW IS FOUND BY THE WINDOW'S WHOLE KEY, off the same scan: this locks Swift's spelling of
    // the key to the one Rust gave the window, and a later process on the same pid does not match.
    let windowKeys = built.panel.rows.flatMap { $0.claude + $0.codex }.map(\.key)
    check("sources: every window of the panel has the row of its own scan",
          !windowKeys.isEmpty && windowKeys.allSatisfy { built.sources[$0]?.id == String(me) })
    check("sources: the same pid with another start is no window of this scan",
          built.sources["\(me):\(mine &+ 1)"] == nil && windowKeys == ["\(me):\(mine)"])
    let waiting = SessionPanelResult.build([row(String(me), "blocked")],
                                           SessionPanelRequest(epoch: 5, seats: [], query: "", savedOrder: []), stateDir: dir)
    check("scan: a waiting window carries its account, since and reason across",
          waiting.panel.waiting.first.map {
              $0.account == "claude:.claude5" && $0.since == "2026-08-12T09:00:00Z" && $0.reason == "Allow this edit?"
          } == true)

    // THE DEMO PAGE needs no live window at all: in a capture the scan's panel is Rust's fixture and the
    // rows it was given (this machine's) do not appear in it. (`demo:` rather than the launch flag, which
    // this suite must leave off until the demo board's own checks have run.)
    let demo = SessionPanelResult.build([row(String(me), "idle")],
                                        SessionPanelRequest(epoch: 6, seats: [], query: "", savedOrder: []), stateDir: dir,
                                        demo: true)
    let projects = Set(demo.panel.rows.map(\.name))
    check("demo: a page with inbox, numbers and seats from no real supervisor",
          demo.panel.waiting.count == 2 && demo.panel.unseen.count == 2 && demo.panel.windows == 24
              && !projects.contains("app") && demo.panel.rows.flatMap { $0.claude + $0.codex }.allSatisfy { $0.number != nil })
}
