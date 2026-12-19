import Foundation

// A menu nothing reports (`/model`, `/config`, `/resume`...) must stop every line Tally would type:
// its Return is a choice in that menu, and on `/model` it saves a default for every new session.
// The screens below are cut from Claude Code 2.1.332 captures at 120 columns.

private let screenRule = String(repeating: "─", count: 120)
private let screenOverlayRule = String(repeating: "▔", count: 120)

private func screen(_ lines: [String]) -> String { lines.joined(separator: "\n") + "\n\n" }

private let modelMenuOnScreen = screen([
    screenOverlayRule,
    "  Select model",
    "  Your pick is the default for new sessions. For other models, use --model.",
    "    1. Default (recommended)  Use the default model (currently Opus 5.5)",
    "    2. Opus ✔                 Opus 5.5 · Best for everyday, complex tasks",
    "  ❯ 4. Sonnet                 Sonnet 5.5 · Efficient for routine tasks",
    "  ● High effort ←/→ to adjust",
    "  s to use this session only · Enter to save · Esc to cancel",
])

private let idleComposer = screen([
    "❯ /model",
    "  ⎿  Set model to Sonnet 5.5 and saved as your default for new sessions with high effort",
    "                                                                          ● high · /effort",
    screenRule,
    "❯ ",
    screenRule,
    "  ⏵⏵ auto mode on (shift+tab to cycle)",
])

// A `/model` menu whose footer carries no cancel words at all, as a release that rewords it would.
private let rewordedModelMenu = [
    "  Select model",
    "    1. Default (recommended)  Use the default model (currently Opus 5.5)",
    "  ❯ 4. Sonnet                 Sonnet 5.5 · Efficient for routine tasks",
    "  Press s for this session only, or Enter to save",
]

// The two dialogs a requested line answers: their footer shares `Esc to cancel` with a menu's.
private let permissionPromptOnScreen = screen([
    screenRule,
    "  Bash command",
    "  Do you want to proceed?",
    "  ❯ 1. Yes",
    "    2. No, and tell Claude what to do differently (esc)",
    "  Esc to cancel · Tab to amend",
])
private let questionOnScreen = screen([
    screenRule,
    "  Which one?",
    "  ❯ 1. This",
    screenRule,
    "    2. Chat about this",
    "  Enter to select · ↑/↓ to navigate · Esc to cancel",
])

private let menuScreens: [(String, String)] = [
    ("/model", modelMenuOnScreen),
    ("/config", screen(["    ↓ 13 more", "  ↓ to navigate · ↑ to switch tabs · Esc to go back"])),
    ("/config, list focus", screen(["    ↓ 13 more",
        "  ↑/↓ to navigate · Space to toggle · / to search · Esc to close"])),
    ("/config, search typed", screen(["  No settings match \"permissions \"",
        "  ↓ to navigate · ↑ to switch tabs · Esc to clear"])),
    ("/permissions", screen(["  ❯ Add a new rule…",
        "  ↓ to navigate · ←/→ to switch · / to search · Esc to close"])),
    ("/resume, footer wrapped by the pane", screen([
        "  Ctrl+A to show all projects · Ctrl+B to only show current branch · Space to preview · "
            + "Ctrl+R to rename · Type to",
        "  search · Enter to resume · Esc to close"])),
    ("/help", screen(["  For more help: https://code.claude.com/docs/en/overview",
        "  ←/→ to switch · Esc to close"])),
    // The history search keeps a border above itself, so it is read under that border.
    ("history search", screen([screenRule, "  Search prompts · everywhere",
        "  ╭──────────────────────────────╮", "  │ /help                        │",
        "  ╰──────────────────────────────╯",
        "  ↑/↓ to navigate · ctrl+s to change scope · Enter to use · Esc to cancel"])),
    ("a footer wrapped inside its words, no border",
     screen(["  Space to preview · Enter to resume · Esc to", "  close"])),
    ("a footer wrapped inside its words, under a border",
     screen([screenRule, "  Search prompts", "  Enter to use · Esc to", "  cancel"])),
    ("/model with no cancel words anywhere, no border under it", screen(rewordedModelMenu)),
    ("a footer split mid-word, no border",
     screen(["  ↑/↓ to navigate · Enter to use · Esc to can", "cel"])),
    ("a footer split mid-word, under a border",
     screen([screenRule, "  Search prompts", "  Enter to use · Esc to can", "  cel"])),
    ("a footer split inside its first word", screen(["  Enter to resume · Es", "c to close"])),
]

private let composerScreens: [(String, String)] = [
    ("the idle composer", idleComposer),
    ("a command list above the composer", screen(["  /model   Set the model", screenRule,
        "❯ /mo", screenRule, "  ⏵⏵ auto mode on (shift+tab to cycle)"])),
    ("footer words and a menu title quoted in the conversation", screen([
        "  Select model", "  s to use this session only · Enter to save · Esc to cancel",
        screenRule, "❯ ", screenRule, "  ⏵⏵ auto mode on (shift+tab to cycle)"])),
    ("footer words quoted right above the composer", screen([
        "  The menu footer says Esc to close", screenRule, "❯ ", screenRule,
        "  ⏵⏵ auto mode on (shift+tab to cycle)"])),
    ("footer words split mid-word, quoted above the composer", screen([
        "  The menu footer says Esc to can", "  cel", screenRule, "❯ ", screenRule,
        "  ⏵⏵ auto mode on (shift+tab to cycle)"])),
    ("the lower case words of a busy turn", screen(["✻ Working… (esc to interrupt)"])),
    ("a draft with the composer's own hint", screen(["                  esc again to clear",
        screenRule, "❯ a draft", screenRule, "  ⏵⏵ auto mode on (shift+tab to cycle)"])),
    ("no border, footer words above the last two lines",
     screen(["  Esc to cancel", "  one more line", "  and the last one"])),
    ("a menu with no cancel words, quoted above the composer",
     screen(rewordedModelMenu + [screenRule, "❯ ", screenRule,
                                 "  ⏵⏵ auto mode on (shift+tab to cycle)"])),
]

private func board(_ registry: Bool?, _ waitingFor: String? = nil, wait: UserWait? = nil) -> SessionTick {
    SessionTick(state: .idle, quiet: .quiet, wait: wait, dialogRegistry: registry,
                dialogWaitingFor: waitingFor)
}
private let clearBoard = board(false)

// Claude Code 2.1.345 menus, real tmux captures of 2026-12-11 (tests/supervisor/fixtures/menu-footer-*): every
// footer is lower case from 2.1.341 on. Bodies are cut to the title, one line and the last three lines.
private func realMenu(_ name: String) -> String {
    (try? String(contentsOfFile: "tests/supervisor/fixtures/menu-footer-claude-2.1.345-\(name)-2026-12-11.txt",
                 encoding: .utf8)) ?? ""
}
private let realMenuMarks: [(String, String)] = [
    ("model", modelMenuTitleWords), ("config", "Esc to go back"), ("resume", "Esc to close"),
    ("permissions", "Esc to close"), ("mcp", "Esc to close"), ("help", "Esc to close"),
    ("status", "Esc to close"), ("hooks", "Esc to close"), ("memory", "Esc to close"),
    ("plugin", "Esc to close"), ("theme", sessionScreenSharedFooterMark),
    ("rewind", sessionScreenSharedFooterMark), ("add-dir", sessionScreenSharedFooterMark),
    ("history-search", sessionScreenSharedFooterMark),
]

// The four ways a read inside tmux can fail.
private let unreadableReadings: [PaneReading] = [
    .unreadable("spawn"), .unreadable("timeout"), .unreadable("exit", rc: 1), .unreadable("empty"),
]

/// One child's screen history and the record it leaves.
private final class Pane {
    var episode = ScreenMenuEpisode()
    let log: URL
    init(_ dir: URL) { log = dir.appendingPathComponent("pane-\(UUID().uuidString.prefix(8)).log") }
    var lines: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
}

func runScreenMenuChecks() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-screenmenu-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date()

    // MARK: - Reading the screen

    for (name, text) in menuScreens {
        check("a menu is read as one: \(name)", sessionScreenMenuOpen(text))
    }
    for (name, text) in composerScreens {
        check("a composer is not: \(name)", !sessionScreenMenuOpen(text))
    }
    // The real 2.1.345 screens: each menu read as one, under the mark of its own footer.
    for (name, mark) in realMenuMarks {
        let text = realMenu(name)
        check("2.1.345 /\(name): the real screen is a menu, under `\(mark)`",
              text.contains("esc to") && sessionScreenMenuMark(text) == mark)
    }
    for name in ["composer-idle", "composer-draft"] {
        let text = realMenu(name)
        check("2.1.345 the real \(name) screen is not a menu", !text.isEmpty && !sessionScreenMenuOpen(text))
    }
    check("2.1.345 lower case footer words quoted right above the composer are not a menu",
          !sessionScreenMenuOpen(screen(["  the menu footer says esc to close", screenRule, "❯ ", screenRule,
                                         "  ⏵⏵ auto mode on (shift+tab to cycle)"])))
    let realModel = modelMenuScreen(realMenu("model"))
    check("2.1.345 /model: the driver reads the lower case footer, its rows, cursor and effort",
          realModel?.footer == .setDefault && realModel?.cursor?.key == "2" && realModel?.effort == "medium"
              && realModel?.rows.count == 6)

    check("the /model menu's footer is found when the pane splits a word of it",
          modelMenuPresent(screen(["  Select model", "  Enter to save · Esc to can", "  cel"]),
                           baseline: nil))

    var captures = 0
    // One tick's probe over `pane`, judged as the supervisor judges it.
    func read(_ reading: PaneReading, on pane: Pane? = nil, after: TimeInterval = 0) -> ScreenMenuProbe {
        let pane = pane ?? Pane(dir)
        return ScreenMenuProbe(capture: { captures += 1; return reading }) {
            settleScreenReading($0, elapsed: $1, episode: &pane.episode, pid: "42",
                                now: now.addingTimeInterval(after), log: pane.log)
        }
    }
    func probe(_ text: String, on pane: Pane? = nil, after: TimeInterval = 0) -> ScreenMenuProbe {
        read(.text(text), on: pane, after: after)
    }
    let once = probe(modelMenuOnScreen)
    check("a probe nobody asked has read nothing", captures == 0)
    check("three questions, one capture", once.open && once.open && once.open && captures == 1)
    once.forget()
    check("…and a forgotten reading is taken again", once.open && captures == 2)
    captures = 0
    let outside = read(.outsideTmux)
    check("outside tmux reads as no menu, asked once",
          !outside.open && !outside.holds && captures == 1)

    // MARK: - The requested line

    // What 2.1.332's registry reads while `/model`, `/config`, `/permissions`, `/help` or `/resume`
    // is on screen: a known dialog, and still not one a line can answer.
    let localMenuBoard = board(true, "dialog open")
    check("a local menu is a known dialog no requested line may answer",
          localMenuBoard.dialogOpen && !localMenuBoard.answerableDialog)
    check("a permission prompt, a question and a hard wait the registry cannot name stay answerable",
          [board(true, "permission prompt"), board(true, "input needed"), board(nil, wait: .hard)]
              .allSatisfy { $0.answerableDialog })
    check("no known dialog is nothing to answer",
          !clearBoard.answerableDialog && !board(nil).answerableDialog)

    final class Station {
        var input: SessionInputState
        var typed: [String] = []
        var picks = 0
        let key = "sm-\(UUID().uuidString.prefix(8))"
        let dir: URL
        let log: URL
        init(_ dir: URL) {
            self.dir = dir
            input = SessionInputState(sessionKey: key, servedEpoch: 0, dir: dir)
            log = dir.appendingPathComponent("\(key).log")
        }
        // The three dialog readings are wired as the supervisor wires them.
        func tick(_ probe: ScreenMenuProbe, at: Date, board: SessionTick = clearBoard,
                  session: SupervisedState = .idle) {
            applySessionInput(&input, session: session, quiet: .quiet, turnEnded: { false },
                              keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                              waitingOnPerson: board.dialogOpen,
                              composerOnlyDialog: board.dialogPossible || probe.holds,
                              menuOpen: { sessionInputMenuOpen(answerableDialog: board.answerableDialog,
                                                               localDialog: board.localDialog,
                                                               probe: probe) },
                              dir: dir, log: log, now: at,
                              pickModel: { _, _ in
                                  self.picks += 1
                                  return SessionModelPickOutcome(outcome: .modelSet, detail: nil,
                                                                 typed: true)
                              },
                              inject: { text, _ in self.typed.append(text); return .done })
        }
        func request(_ request: SessionInputRequest) {
            try? writeSessionInputRequest(request, sessionKey: key, dir: dir)
        }
        var pending: Bool { readSessionInputRequest(sessionKey: key, dir: dir) != nil }
        var result: SessionInputResult? { readSessionInputResult(sessionKey: key, dir: dir) }
        func lines(_ needle: String) -> Int {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                .components(separatedBy: "\n").filter { $0.contains(needle) }.count
        }
    }
    let epoch = Int(now.timeIntervalSince1970 * 1000)

    captures = 0
    let clear = Station(dir)
    clear.request(SessionInputRequest(epoch: epoch, text: "/clear"))
    let clearPane = Pane(dir)
    for tick in 0 ..< 3 {
        clear.tick(probe(modelMenuOnScreen, on: clearPane, after: Double(tick) * 2),
                   at: now.addingTimeInterval(Double(tick) * 2), board: localMenuBoard)
    }
    check("a /clear against an open menu types nothing and stays queued",
          clear.typed.isEmpty && clear.pending && clear.input.servedEpoch == 0 && clear.result == nil)
    check("…reading the screen on each tick, so the stretch is on the record", captures == 3)
    check("…leaving one held line for the whole wait",
          clear.lines("input=held-menu ") == 1 && clear.lines("text=/clear") == 1)
    clear.tick(probe(idleComposer, on: clearPane, after: 8), at: now.addingTimeInterval(8))
    check("…not on the first reading without the menu", clear.typed.isEmpty && clear.pending)
    clear.tick(probe(idleComposer, on: clearPane, after: 10), at: now.addingTimeInterval(10))
    check("…and is typed once the menu is gone",
          clear.typed == ["/clear"] && !clear.pending && clear.result?.outcome == "submitted"
              && clear.lines("input=submitted ") == 1)

    // The history search reads as `idle` in the registry: only the screen shows it.
    let searching = Station(dir)
    searching.request(SessionInputRequest(epoch: epoch, text: "hello"))
    searching.tick(probe(menuScreens[7].1), at: now)
    check("a menu the registry does not report holds the line too",
          searching.typed.isEmpty && searching.pending)

    let stale = Station(dir)
    stale.request(SessionInputRequest(epoch: epoch, text: "hello"))
    stale.tick(probe(modelMenuOnScreen), at: now)
    stale.tick(probe(modelMenuOnScreen), at: now.addingTimeInterval(sessionInputQueuedLife + 1))
    check("a menu that outlasts the request ends it unsent, and the answer says why",
          stale.typed.isEmpty && !stale.pending && stale.result?.outcome == "refused-expired"
              && stale.result?.detail?.contains("a menu was open") == true)

    // `waiting` with no name, and a hard wait with no registry to name it, both count as a dialog a
    // line may answer. Neither may carry a line into a menu the screen shows for what it is.
    let unnamed = [("waiting with no waitingFor", board(true)),
                   ("a hard wait with no registry", board(nil, wait: .hard))]
    for (source, waiting) in unnamed {
        let held = Station(dir)
        held.request(SessionInputRequest(epoch: epoch, text: "hello"))
        let pane = Pane(dir)
        held.tick(probe(modelMenuOnScreen, on: pane), at: now, board: waiting)
        held.tick(probe(modelMenuOnScreen, on: pane, after: 2), at: now.addingTimeInterval(2),
                  board: waiting)
        check("\(source): a /model menu holds the line, on one held line",
              waiting.answerableDialog && held.typed.isEmpty && held.pending && held.result == nil
                  && held.lines("input=held-menu ") == 1)
        held.tick(probe(idleComposer, on: pane, after: 4), at: now.addingTimeInterval(4), board: waiting)
        held.tick(probe(idleComposer, on: pane, after: 6), at: now.addingTimeInterval(6), board: waiting)
        check("\(source): and it is sent once the menu is gone",
              held.typed == ["hello"] && !held.pending)
    }

    func typedAtOnce(_ screenText: String?, _ board: SessionTick) -> Bool {
        let station = Station(dir)
        station.request(SessionInputRequest(epoch: epoch, text: "1"))
        station.tick(screenText.map { probe($0) } ?? read(.outsideTmux), at: now, board: board)
        return station.typed == ["1"] && !station.pending && station.lines("input=held-menu ") == 0
    }
    let answerable = unnamed + [("a permission prompt", board(true, "permission prompt"))]
    // Everything that reads as a menu for what it is: all but the screens whose only word is the
    // shared one.
    for (name, text) in menuScreens where !text.filter({ !$0.isWhitespace }).contains("Esctocancel")
        || name.hasPrefix("/model") {
        for (source, waiting) in answerable {
            check("\(source): held by \(name)", !typedAtOnce(text, waiting))
        }
    }
    check("a footer holding the shared mark and another holds an answer too",
          !typedAtOnce(screen(["  Enter to use · Esc to cancel · Esc to close"]), board(true)))
    for (name, text) in [("a permission prompt", permissionPromptOnScreen),
                         ("a question", questionOnScreen)] {
        for (source, waiting) in answerable {
            captures = 0
            check("\(source): \(name) on screen takes the line, on one capture",
                  typedAtOnce(text, waiting) && captures == 1)
        }
        check("with no known dialog \(name) on screen holds the line",
              !typedAtOnce(text, clearBoard))
    }

    captures = 0
    let busy = Station(dir)
    busy.tick(probe(modelMenuOnScreen), at: now)
    busy.request(SessionInputRequest(epoch: epoch, text: "hello"))
    busy.tick(probe(modelMenuOnScreen), at: now, session: .working)
    // `composerOnlyDialog` is handed `probe.holds` above, as the supervisor's `dialogHeld` is: it
    // may only be evaluated by a line about to be typed.
    check("no request, or one held by something else: the screen is not read",
          busy.typed.isEmpty && captures == 0)

    let pick = Station(dir)
    pick.request(SessionInputRequest(epoch: epoch, text: "/model", intent: sessionModelRequestIntent,
                                     model: "opus"))
    let pickPane = Pane(dir)
    pick.tick(probe(modelMenuOnScreen, on: pickPane), at: now)
    check("a model pick waits out an open menu instead of being consumed",
          pick.picks == 0 && pick.pending && pick.result == nil)
    pick.tick(probe(idleComposer, on: pickPane, after: 2), at: now.addingTimeInterval(2))
    pick.tick(probe(idleComposer, on: pickPane, after: 4), at: now.addingTimeInterval(4))
    check("…and runs once it is gone", pick.picks == 1 && !pick.pending)

    // MARK: - The requested line with no screen to read (outside tmux)

    let unseen = Station(dir)
    unseen.request(SessionInputRequest(epoch: epoch, text: "/clear"))
    unseen.tick(read(.outsideTmux), at: now, board: localMenuBoard)
    unseen.tick(read(.outsideTmux), at: now.addingTimeInterval(2), board: localMenuBoard)
    check("no screen and a registry naming a local menu: the line waits, on one held line",
          unseen.typed.isEmpty && unseen.pending && unseen.result == nil
              && unseen.input.servedEpoch == 0 && unseen.lines("input=held-menu ") == 1)
    unseen.tick(read(.outsideTmux), at: now.addingTimeInterval(4))
    check("…and is typed once the registry reads clear",
          unseen.typed == ["/clear"] && !unseen.pending && unseen.result?.outcome == "submitted")

    let unseenStale = Station(dir)
    unseenStale.request(SessionInputRequest(epoch: epoch, text: "hello"))
    unseenStale.tick(read(.outsideTmux), at: now, board: localMenuBoard)
    unseenStale.tick(read(.outsideTmux), at: now.addingTimeInterval(sessionInputQueuedLife + 1),
                     board: localMenuBoard)
    check("…or ends unsent when it outlasts the request, and the answer says why",
          unseenStale.typed.isEmpty && !unseenStale.pending
              && unseenStale.result?.outcome == "refused-expired"
              && unseenStale.result?.detail?.contains("a menu was open") == true)

    check("no screen and a prompt the line may answer: typed",
          typedAtOnce(nil, board(true, "permission prompt"))
              && typedAtOnce(nil, board(true, "input needed")))
    check("no screen and no local menu in the registry, read clear or unreadable: typed",
          typedAtOnce(nil, clearBoard) && typedAtOnce(nil, board(nil)))
    // The registry's name for a local menu holds the line whatever the capture shows: it can come
    // back empty mid-redraw, or still showing the composer.
    for (shown, reading) in [("an empty capture", PaneReading.unreadable("empty")),
                             ("a composer on screen", .text(idleComposer)),
                             ("no screen", .outsideTmux)] {
        let named = Station(dir)
        named.request(SessionInputRequest(epoch: epoch, text: "hello"))
        named.tick(read(reading), at: now, board: localMenuBoard)
        check("a local menu in the registry holds the line: \(shown)",
              named.typed.isEmpty && named.pending && named.result == nil
                  && named.lines("input=held-menu ") == 1)
        named.tick(probe(idleComposer), at: now.addingTimeInterval(2))
        check("…and the next tick that reads it idle sends it: \(shown)",
              named.typed == ["hello"] && !named.pending)
    }

    // MARK: - The requested line with a screen in tmux that cannot be read

    for reading in unreadableReadings {
        for (registry, known) in [("clear", clearBoard), ("unreadable", board(nil))] {
            let blind = Station(dir)
            blind.request(SessionInputRequest(epoch: epoch, text: "hello"))
            blind.tick(read(reading), at: now, board: known)
            check("registry \(registry), \(reading): the line waits, on one held line",
                  blind.typed.isEmpty && blind.pending && blind.result == nil
                      && blind.lines("input=held-menu ") == 1)
        }
        let answer = Station(dir)
        let prompt = board(true, "permission prompt")
        answer.request(SessionInputRequest(epoch: epoch, text: "1"))
        answer.tick(read(reading), at: now, board: prompt)
        check("\(reading): even a line answering a prompt waits",
              answer.typed.isEmpty && answer.pending)
        answer.tick(probe(permissionPromptOnScreen), at: now.addingTimeInterval(2), board: prompt)
        check("\(reading): and goes once the prompt is read", answer.typed == ["1"] && !answer.pending)
    }

    // MARK: - The six writers nobody asked for

    func acct(_ id: String, session: Double) -> Snapshot.Account {
        Snapshot.Account(id: id, provider: "claude", label: id, launchHome: "/tmp/\(id)",
                         sessionRemaining: session, weeklyRemaining: 88, modelRemaining: 88,
                         sessionResetsAt: now.addingTimeInterval(3 * 3600),
                         weeklyResetsAt: now.addingTimeInterval(90 * 3600),
                         modelResetsAt: now.addingTimeInterval(90 * 3600), modelWindowName: "fable",
                         resetCreditsAvailable: nil, isStale: false, error: nil)
    }
    func fleet(_ current: Snapshot.Account) -> Snapshot {
        Snapshot(version: 2, generatedAt: now, accounts: [current, acct("B", session: 95)])
    }
    let log = dir.appendingPathComponent("writers.log")
    let offer = CapResumeState.Offer(at: now.addingTimeInterval(-60), conversation: "abc",
                                     line: "carry on")

    /// Each writer as one tick of it over its own state. `due` false is a tick with nothing owed.
    typealias Writer = (_ due: Bool, _ session: SupervisedState, _ gate: ScreenMenuProbe) -> Void
    var typed = 0
    let injected: (String, SessionInputDraftGuard) -> SessionInputInjection = { _, _ in
        typed += 1
        return .done
    }
    func hostHealth() -> Writer {
        var state = HostHealthKnockState()
        let alarm = HostHealthAlarm(at: now.addingTimeInterval(-30), load1: 5.65,
                                    freeBytes: 127_000_000_000, top: [])
        let report = HostHealthReport(sampledAt: now.addingTimeInterval(-10), load1: 5.65, cores: 8,
                                      freeBytes: 127_000_000_000, state: .alarmed,
                                      since: now.addingTimeInterval(-30), lastAlarm: alarm)
        return { due, session, gate in
            applyHostHealthKnock(&state, pid: "sm-host", typedAlready: false, session: session,
                                 quiet: .quiet, turnEnded: { false }, keyboardIdle: true,
                                 relaunchPlanned: false, draftSuspected: false,
                                 waitingOnPerson: gate.holds,
                                 modified: { _ in due ? now.addingTimeInterval(-10) : nil },
                                 read: { _ in report }, now: now, log: log, dir: dir,
                                 inject: injected)
        }
    }
    func quota() -> Writer {
        var state = QuotaKnockState(forced: true)
        var idle = QuotaKnockState(forced: false)
        return { due, session, gate in
            let current = acct("A", session: due ? 10 : 95)
            func run(_ state: inout QuotaKnockState) {
                applyQuotaKnock(&state, pid: "sm-quota", provider: "claude", account: current,
                                primaryModel: "fable", typedAlready: false, session: session,
                                quiet: .quiet, turnEnded: { false }, keyboardIdle: true,
                                relaunchPlanned: false, draftSuspected: false,
                                waitingOnPerson: gate.holds, counting: { _ in 2 },
                                loaded: (fleet(current), nil), now: now, log: log, dir: dir,
                                inject: injected)
            }
            if due { run(&state) } else { run(&idle) }
        }
    }
    func limitReset() -> Writer {
        var state = CapLimitResetState()
        let pending = PendingCapRecovery(cappedAccountID: "A", cappedAt: now.addingTimeInterval(-60),
                                         primaryModel: "fable", recoveryResetsAt: nil,
                                         nextRetry: .distantPast, reason: "", capScope: .session)
        return { due, session, gate in
            applyCapLimitReset(&state, pendingCap: pending, pid: "sm-reset", childPID: 9701,
                               accountLabel: "A", holding: due, typedAlready: false,
                               session: session, quiet: .quiet, turnEnded: { false },
                               keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                               waitingOnPerson: gate.holds,
                               settings: { LimitResetSettings(autoReset: true, noticeShown: true) },
                               now: now, log: log,
                               settingsURL: dir.appendingPathComponent("limit-reset.json"),
                               announce: { _ in }, inject: injected)
        }
    }
    func capResume() -> Writer {
        var state = CapResumeState(offer: offer)
        var unarmed = CapResumeState()
        return { due, session, gate in
            func run(_ state: inout CapResumeState) {
                applyCapResume(&state, pid: "sm-resume", typedAlready: false, session: session,
                               quiet: .quiet, turnEnded: { false }, keyboardIdle: true,
                               relaunchPlanned: false, draftSuspected: false,
                               waitingOnPerson: gate.holds, caughtUp: true, userTurnAt: nil,
                               conversation: "abc", now: now, log: log, inject: injected)
            }
            if due { run(&state) } else { run(&unarmed) }
        }
    }
    func restartWake() -> Writer {
        var state = RestartWakeState()
        var unarmed = RestartWakeState()
        var offered = false
        return { due, session, gate in
            func run(_ state: inout RestartWakeState, _ candidate: CapResumeState.Offer?) {
                applyRestartWake(&state, pid: "sm-wake", candidate: candidate, source: "roster",
                                 launchedAt: offer.at, noticeUUID: nil, answeredAt: nil,
                                 typedAlready: false, session: session, quiet: .quiet,
                                 turnEnded: { false }, keyboardIdle: true, relaunchPlanned: false,
                                 draftSuspected: false, waitingOnPerson: gate.holds, caughtUp: true,
                                 userTurnAt: nil, conversation: "abc", now: now, log: log,
                                 inject: injected)
            }
            if due {
                run(&state, offered ? nil : offer)
                offered = true
            } else {
                run(&unarmed, nil)
            }
        }
    }
    func overloadRevert() -> Writer {
        var state = OverloadRevertState()
        var ledger = ModelGapLedger()
        let event = OverloadFallbackEvent(at: now.addingTimeInterval(-60), from: "claude-sonnet-5-5",
                                          to: "claude-opus-5-5", trigger: "server_error",
                                          uuid: "screen-menu-event")
        return { due, session, gate in
            let gap = attributeModelGap(
                declared: "sonnet", source: .app, executing: "sonnet",
                facts: ModelGapFacts(observed: "claude-opus-5-5", overload: due ? event : nil),
                ledger: ledger, quotaEvidence: { false }, now: now)
            applyOverloadRevert(&state, ledger: &ledger, pid: "sm-revert", gap: gap,
                                providerID: "claude", mode: .act, hookInstalled: true,
                                typedAlready: false, session: session, quiet: .quiet,
                                turnEnded: { false }, keyboardIdle: true, relaunchPlanned: false,
                                draftSuspected: false, waitingOnPerson: gate.holds, now: now,
                                log: log, pickModel: { _, _ in
                                    typed += 1
                                    return SessionModelPickOutcome(outcome: .modelSet, detail: nil,
                                                                   typed: true)
                                })
        }
    }
    let writers: [(String, () -> Writer)] = [
        ("host-health knock", hostHealth), ("quota knock", quota), ("limit reset", limitReset),
        ("cap resume", capResume), ("restart wake", restartWake), ("overload revert", overloadRevert),
    ]
    for (name, make) in writers {
        let blind = make()
        typed = 0
        for reading in unreadableReadings {
            captures = 0
            blind(true, .idle, read(reading))
            check("\(name): holds on \(reading)", captures == 1 && typed == 0)
        }
        blind(true, .idle, read(.outsideTmux))
        check("\(name): and types outside tmux", typed == 1)

        let writer = make()
        let pane = Pane(dir)
        typed = 0
        captures = 0
        writer(false, .idle, probe(modelMenuOnScreen))
        check("\(name): a tick with nothing due does not read the screen", captures == 0 && typed == 0)
        writer(true, .working, probe(modelMenuOnScreen))
        check("\(name): nor does one the session's own turn already holds",
              captures == 0 && typed == 0)
        writer(true, .idle, probe(modelMenuOnScreen, on: pane))
        check("\(name): holds while a menu is on screen", captures == 1 && typed == 0)
        writer(true, .idle, probe(idleComposer, on: pane, after: 2))
        check("\(name): and on the first reading without it", typed == 0)
        writer(true, .idle, probe(idleComposer, on: pane, after: 4))
        check("\(name): and types, unspent, once the menu is gone", typed == 1)
    }

    // MARK: - The record of a menu on screen

    let episodes = Pane(dir)
    var recordedAtAnswer: [Int] = []
    func note(_ text: String, after: TimeInterval) {
        _ = probe(text, on: episodes, after: after).verdict
        recordedAtAnswer.append(episodes.lines.count)
    }
    note(idleComposer, after: 0)
    note(modelMenuOnScreen, after: 2)
    note(modelMenuOnScreen, after: 4)
    note(idleComposer, after: 32)
    note(idleComposer, after: 34)
    check("each line is on the record by the time the writer that asked has its answer",
          recordedAtAnswer == [0, 1, 1, 1, 2])
    check("one stretch of a menu leaves two lines: its mark, then its length and the closing shape",
          episodes.lines.count == 2
              && episodes.lines[0].hasSuffix("input=menu-open pid=42 mark=Select model")
              && episodes.lines[1].hasSuffix("input=menu-closed pid=42 after=32s "
                                             + "shape=lines7.borders2.composer1"))
    // Nothing read off the screen reaches the log, whatever stands on its last line.
    let secret = "  API_KEY=fake-not-a-secret-0000"
    note(screen(["  ↑/↓ to navigate · Esc to close", secret]), after: 40)
    check("the record names the mark that matched and none of the screen",
          episodes.lines.last?.hasSuffix("input=menu-open pid=42 mark=Esc to close") == true)
    note(screen([secret, screenRule, "❯ " + secret, screenRule, "  a status line"]), after: 42)
    note(screen([secret, screenRule, "❯ " + secret, screenRule, "  a status line"]), after: 44)
    _ = read(.unreadable("timeout"), on: episodes, after: 46).verdict
    check("…nor do the closing and unreadable lines",
          episodes.lines.count == 5 && !episodes.lines.joined().contains("fake-not-a-secret"))
    check("the shape tells a composer from a frame without one",
          sessionScreenShape(idleComposer) == "lines7.borders2.composer1"
              && sessionScreenShape(screen([screenRule, "  Search prompts · everywhere",
                                            "  │ /help │"])) == "lines3.borders1.composer0")

    // MARK: - Closing a menu takes two readings apart in time

    func rule(_ pane: Pane, _ reading: PaneReading, _ after: TimeInterval) -> ScreenVerdict {
        read(reading, on: pane, after: after).verdict
    }
    let menu = PaneReading.text(modelMenuOnScreen), gone = PaneReading.text(idleComposer)
    func closedLines(_ pane: Pane) -> Int { pane.lines.filter { $0.contains("menu-closed") }.count }

    let half = Pane(dir)
    _ = rule(half, menu, 0)
    check("one reading without the menu does not close it",
          rule(half, gone, 2) == .settling && closedLines(half) == 0)
    check("a second one, later, does",
          rule(half, gone, 4) == .clear && closedLines(half) == 1
              && half.lines.last?.contains("menu-closed pid=42 after=4s ") == true)
    let reread = Pane(dir)
    _ = rule(reread, menu, 0)
    _ = rule(reread, gone, 2)
    check("a second reading inside the same redraw is not enough",
          rule(reread, gone, 2.1) == .settling && rule(reread, gone, 3.4) == .settling
              && rule(reread, gone, 3.5) == .clear)
    let back = Pane(dir)
    _ = rule(back, menu, 0)
    _ = rule(back, gone, 2)
    _ = rule(back, menu, 4)
    check("the menu seen again starts the count over",
          rule(back, gone, 6) == .settling && rule(back, gone, 8) == .clear)
    let between = Pane(dir)
    _ = rule(between, menu, 0)
    _ = rule(between, gone, 2)
    check("an unreadable reading neither closes it nor restarts the count",
          rule(between, .unreadable("timeout"), 4) == .unreadable && closedLines(between) == 0
              && rule(between, gone, 4.1) == .clear)
    check("a screen with no menu on record is clear at once",
          rule(Pane(dir), gone, 0) == .clear)
    let partialGone = Pane(dir)
    _ = rule(partialGone, menu, 0)
    check("a partial screen without the menu never closes it, before or past the settle gap, and is not a failed read",
          rule(partialGone, .partial(idleComposer), 2) == .settling
              && rule(partialGone, .partial(idleComposer), 3.5) == .settling
              && rule(partialGone, .partial(idleComposer), 400) == .settling
              && closedLines(partialGone) == 0 && partialGone.episode.since != nil
              && !partialGone.episode.gaveUp
              && !partialGone.lines.contains { $0.contains("screen-unreadable") })
    check("…a whole screen without it then closes it as any other",
          rule(partialGone, gone, 401) == .settling && rule(partialGone, gone, 402.5) == .clear
              && closedLines(partialGone) == 1)
    let partialBetween = Pane(dir)
    _ = rule(partialBetween, menu, 0)
    _ = rule(partialBetween, gone, 2)
    check("a partial screen between two whole ones neither closes the menu nor restarts the count",
          rule(partialBetween, .partial(idleComposer), 3) == .settling && closedLines(partialBetween) == 0
              && rule(partialBetween, gone, 3.5) == .clear && closedLines(partialBetween) == 1)
    let partialOpened = Pane(dir)
    check("a menu opened on a partial screen is closed by a whole one as any other",
          rule(partialOpened, .partial(modelMenuOnScreen), 0) == .menu(modelMenuTitleWords)
              && rule(partialOpened, gone, 2) == .settling && rule(partialOpened, gone, 4) == .clear
              && closedLines(partialOpened) == 1)

    // MARK: - A screen that stays unreadable

    let stretch = Pane(dir)
    _ = settleScreenReading(.unreadable("timeout"), elapsed: 1.002, episode: &stretch.episode,
                            pid: "42", now: now, log: stretch.log)
    _ = rule(stretch, .unreadable("timeout"), 2)
    check("a stretch of one reason is one line, with how long the read took",
          stretch.lines.count == 1 && stretch.lines[0].hasSuffix(
              "input=screen-unreadable pid=42 reason=timeout ms=1002 episode=none"))
    _ = rule(stretch, .unreadable("exit", rc: 1), 4)
    check("a new reason is a new line, with the exit code",
          stretch.lines.count == 2
              && stretch.lines[1].contains("input=screen-unreadable pid=42 reason=exit rc=1 ms="))
    _ = rule(stretch, gone, 6)
    check("reading it again closes the stretch",
          stretch.lines.count == 3
              && stretch.lines[2].hasSuffix("input=screen-readable pid=42 after=6s"))
    let during = Pane(dir)
    _ = rule(during, menu, 0)
    _ = rule(during, .unreadable("empty"), 2)
    check("a stretch that starts with a menu on record says so",
          during.lines.last?.contains("reason=empty ms=") == true
              && during.lines.last?.hasSuffix("episode=open") == true)

    for (last, first) in [("none", nil), ("clear", gone), ("menu", menu)] {
        let broken = Pane(dir)
        if let first { _ = rule(broken, first, 0) }
        let held = stride(from: 2.0, through: 301, by: 30).map { rule(broken, .unreadable("exit"), $0) }
            + [rule(broken, .unreadable("exit"), 301)]
        check("last=\(last): held up to the limit", held.allSatisfy { $0 == .unreadable })
        let given = rule(broken, .unreadable("exit"), 302)
        check("last=\(last): given up at the limit, on one line",
              given == .noScreen && rule(broken, .unreadable("timeout"), 304) == .noScreen
                  && broken.lines.filter { $0.contains("gave-up") }.count == 1
                  && broken.lines.last?.hasSuffix(
                      "input=screen-unreadable pid=42 reason=exit gave-up after=300s last=\(last)") == true)
        check("last=\(last): a long quiet does not take that back",
              rule(broken, .unreadable("exit"), 1000) == .noScreen)
        let named = Station(dir)
        named.request(SessionInputRequest(epoch: epoch, text: "hello"))
        named.tick(read(.unreadable("exit"), on: broken, after: 1002), at: now, board: localMenuBoard)
        check("last=\(last): the registry's local menu still holds", named.typed.isEmpty && named.pending)
        named.tick(read(.unreadable("exit"), on: broken, after: 1004), at: now.addingTimeInterval(2))
        check("last=\(last): and a clear registry sends", named.typed == ["hello"])
        _ = rule(broken, gone, 1006)
        check("last=\(last): a read ends the giving up, and the next failure holds again",
              !broken.episode.gaveUp && broken.lines.contains { $0.contains("input=screen-readable") }
                  && rule(broken, .unreadable("exit"), 1008) == .unreadable)
    }
    let apart = Pane(dir)
    _ = rule(apart, .unreadable("timeout"), 0)
    check("two failures far apart are not one long stretch",
          rule(apart, .unreadable("timeout"), 400) == .unreadable
              && !apart.lines.contains { $0.contains("gave-up") })

    // MARK: - A herdr screen the core marks partial

    // A herdr Core terminal taken back after a crash answers `complete:false` for good, with the history
    // search on screen: a fake core on a real socket, read through the real FFI, over 400 seconds.
    let corePath = "/tmp/tally-hp-\(getpid()).sock"
    unlink(corePath)
    let coreFd = socket(AF_UNIX, SOCK_STREAM, 0)
    var coreAddress = sockaddr_un()
    coreAddress.sun_family = sa_family_t(AF_UNIX)
    coreAddress.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    corePath.withCString { source in
        withUnsafeMutableBytes(of: &coreAddress.sun_path) {
            $0.copyBytes(from: UnsafeRawBufferPointer(start: source, count: corePath.utf8.count + 1))
        }
    }
    let coreBound = withUnsafePointer(to: &coreAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(coreFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    check("the fake herdr core is listening", coreBound == 0 && listen(coreFd, 4) == 0)
    defer { close(coreFd); unlink(corePath) }
    let partialScreen = menuScreens[7].1
    // The same menu with its footer line cut off: no mark, which is how a partial screen loses the tail.
    let menuNoFooter = partialScreen.components(separatedBy: "\n").filter { !$0.contains("Esc to cancel") }
        .joined(separator: "\n")
    check("the history search without its footer carries no menu mark", sessionScreenMenuMark(menuNoFooter) == nil)
    func coreReply(_ request: [String: Any]) -> Data {
        let result: [String: Any] = request["method"] as? String == "hello"
            ? ["generation": 1, "core": ["id": "C1"]]
            : ["complete": false, "how": "screen", "text": partialScreen]
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": request["id"] ?? 0, "result": result]
        return ((try? JSONSerialization.data(withJSONObject: reply)) ?? Data()) + Data("\n".utf8)
    }
    DispatchQueue.global().async {
        while true {
            let connection = accept(coreFd, nil, nil)
            if connection < 0 { break }
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let got = Darwin.read(connection, &buffer, buffer.count)
                if got <= 0 { break }
                pending.append(contentsOf: buffer[0 ..< got])
                while let end = pending.firstIndex(of: 10) {
                    let line = pending[pending.startIndex ..< end]
                    pending.removeSubrange(pending.startIndex ... end)
                    if let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                        let reply = coreReply(request)
                        _ = reply.withUnsafeBytes { write(connection, $0.baseAddress, reply.count) }
                    }
                }
            }
            close(connection)
        }
    }
    let partialPane = Pane(dir)
    let partialHeld = Station(dir)
    partialHeld.request(SessionInputRequest(epoch: epoch, text: "hello"))
    var partialHolds: [Bool] = [], partialTexts: [String?] = [], partialGates: [SessionInputHold?] = []
    for tick in stride(from: 0.0, through: 400, by: 50) {
        let p = read(screenReading(.herdrCore(terminal: "t1", socket: corePath)), on: partialPane, after: tick)
        partialHeld.tick(p, at: now.addingTimeInterval(tick))
        partialHolds.append(p.holds)
        partialTexts.append(p.text)
        partialGates.append(automaticSessionInputHold(state: .idle, quiet: .quiet, turnEnded: true,
                                                      keyboardIdle: true, relaunchPlanned: false,
                                                      dialogPossible: clearBoard.dialogPossible || p.holds))
    }
    check("a partial herdr screen with the history search holds for 400 seconds, past the 300",
          partialHolds.count == 9 && partialHolds.allSatisfy { $0 })
    check("…every automatic writer is held by it, and nothing is typed",
          partialGates.allSatisfy { $0 == .dialog } && partialHeld.typed.isEmpty && partialHeld.pending)
    check("…it is never given up on, and is not a screen read",
          !partialPane.lines.contains { $0.contains("gave-up") } && partialTexts.allSatisfy { $0 == nil }
              && partialPane.lines.filter { $0.contains("menu-open pid=42 mark=Esc to cancel") }.count == 1)

    // A partial screen with no menu on it is a failed read, counted toward the 300 seconds like the others.
    let thin = Pane(dir)
    let thinHeld = stride(from: 0.0, through: 270, by: 30).map { rule(thin, .partial(idleComposer), $0) }
        + [rule(thin, .partial(idleComposer), 299)]
    check("a partial screen without a menu is held as a failed read until the limit",
          thinHeld.allSatisfy { $0 == .unreadable } && thin.lines.count == 1
              && thin.lines[0].contains("input=screen-unreadable pid=42 reason=partial ms=")
              && thin.lines[0].hasSuffix("episode=none"))
    let thinGiven = Station(dir)
    thinGiven.request(SessionInputRequest(epoch: epoch, text: "hello"))
    check("…given up at 300 seconds on one line, and it is not a read",
          rule(thin, .partial(idleComposer), 302) == .noScreen && thin.episode.gaveUp && !thin.episode.hasRead
              && thin.lines.filter { $0.contains("gave-up") }.count == 1
              && thin.lines.last?.hasSuffix("reason=partial gave-up after=300s last=none") == true
              && !thin.lines.contains { $0.contains("screen-readable") })
    thinGiven.tick(read(.partial(idleComposer), on: thin, after: 304), at: now.addingTimeInterval(304))
    check("…and then the registry alone speaks: the queued line goes", thinGiven.typed == ["hello"])

    // A menu that shows up on a partial screen after the giving up holds again, and only a whole screen ends it.
    let reopened = Station(dir)
    reopened.request(SessionInputRequest(epoch: epoch, text: "hello"))
    var reopenedHolds: [Bool] = [], reopenedGates: [SessionInputHold?] = []
    for tick in [400.0, 402] {
        let p = read(.partial(menuScreens[7].1), on: thin, after: tick)
        reopened.tick(p, at: now.addingTimeInterval(tick))
        reopenedHolds.append(p.holds)
        reopenedGates.append(automaticSessionInputHold(state: .idle, quiet: .quiet, turnEnded: true,
                                                       keyboardIdle: true, relaunchPlanned: false,
                                                       dialogPossible: p.holds))
    }
    check("a menu on a partial screen holds after the giving up, and it is still given up",
          reopenedHolds == [true, true] && reopenedGates.allSatisfy { $0 == .dialog }
              && reopened.typed.isEmpty && thin.episode.gaveUp
              && !thin.lines.contains { $0.contains("screen-readable") })
    // The sequence a herdr core that keeps the menu's tail off the screen produced past the giving up.
    var cutHolds: [Bool] = [], cutGates: [SessionInputHold?] = []
    for tick in [402.0, 403.49, 403.5, 700] {
        let p = read(.partial(menuNoFooter), on: thin, after: tick)
        reopened.tick(p, at: now.addingTimeInterval(tick))
        cutHolds.append(p.holds)
        cutGates.append(automaticSessionInputHold(state: .idle, quiet: .quiet, turnEnded: true,
                                                  keyboardIdle: true, relaunchPlanned: false,
                                                  dialogPossible: p.holds))
    }
    check("…a partial screen of the same menu without its footer does not close it after the giving up, and every writer stays held",
          cutHolds == [true, true, true, true] && cutGates.allSatisfy { $0 == .dialog }
              && reopened.typed.isEmpty && reopened.pending
              && rule(thin, .partial(idleComposer), 701) == .settling
              && closedLines(thin) == 0 && thin.episode.since != nil && thin.episode.gaveUp)
    let ended = read(.text(idleComposer), on: thin, after: 703.5)
    check("…and a whole screen ends the giving up at once and, a settle gap later, the menu",
          rule(thin, .text(idleComposer), 702) == .settling && !thin.episode.gaveUp
              && thin.lines.contains { $0.contains("input=screen-readable") }
              && ended.verdict == .clear && closedLines(thin) == 1)
    reopened.tick(ended, at: now.addingTimeInterval(703.5))
    check("…and a real clear lets the queued line go", reopened.typed == ["hello"])

    // MARK: - Where a reading comes from

    check("outside tmux is not a failed read",
          tmuxPaneCapture(environment: [:]) == .outsideTmux
              && tmuxPaneCapture(environment: ["TMUX_PANE": ""]) == .outsideTmux)
    let runs: [(CommandRun, CommandRun, PaneReading)] = [
        (runCommand("/bin/echo", ["hi"], timeout: 30), .output("hi"), .text("hi")),
        (runCommand("/usr/bin/true", [], timeout: 30), .output(""), .unreadable("empty")),
        (runCommand("/bin/sh", ["-c", "exit 3"], timeout: 30), .exited(3), .unreadable("exit", rc: 3)),
        (runCommand("/bin/sleep", ["5"], timeout: 0.3), .timedOut, .unreadable("timeout")),
        (runCommand("/nonexistent/tmux", [], timeout: 30), .spawnFailed, .unreadable("spawn")),
    ]
    for (run, expected, reading) in runs {
        check("a run ending \(expected) reads as \(reading) (ran \(run))",
              run == expected && paneReading(run) == reading)
    }

    // MARK: - The supervisor's wiring

    // A suite cannot drive the tick (it is the whole supervisor), so its wiring is locked as source.
    let loop = supervisorAllFiles()
    check("the tick reads this pane's screen, and records each stretch of a menu as it reads",
          loop.contains("let screenMenu = ScreenMenuProbe(capture: { tmuxPaneCapture() }) { [self] in\n"
                        + "            settleScreenReading($0, elapsed: $1, episode: &screenEpisode, "
                        + "pid: supervisorPID)")
              && loop.contains("let screenEpisode = ScreenMenuEpisode()")
              && loop.contains("var dialogHeld: Bool { dialogKnown || screenMenu.holds }"))
    check("…asks it for a requested line, told whether that line may be answering a prompt",
          loop.contains("menuOpen: { sessionInputMenuOpen(answerableDialog: board.answerableDialog,\n")
              && loop.contains("localDialog: board.localDialog, probe: screenMenu) },"))
    let sync = (try? String(contentsOfFile: "TallyCLI/SessionStateSync.swift", encoding: .utf8)) ?? ""
    check("…on the registry's own name for the dialog, read on this tick",
          sync.contains("dialogWaitingFor: reading.flatMap { $0.isWaiting ? $0.waitingFor : nil },"))
    check("…reads it again after a model pick of its own",
          loop.contains("defer { screenMenu.forget() }"))
}
