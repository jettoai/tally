import Foundation

// B-5936: Claude Code 2.1.333's "This session belongs to another account" dialog after a move onto
// another account. Its Return picks the row under the cursor, which starts on Exit, so every writer
// must hold on it; a minute of it goes on the record; and the "Copy to ... and continue" that ends it
// moves the conversation to a new id, which the resume offers must follow rather than drop.

// The failing sample, verbatim: tmux capture of baton-line4 at 2026-12-01 17:40:33 (+08:00).
private let ownerDialogCaptured = [
    "  This session belongs to another account",
    "  Started as    another account",
    "  Logged in as  albert6@bigdata.com.tw",
    "  ❯ Exit Claude Code",
    "    Change login",
    "    Copy to albert6@bigdata.com.tw and continue",
    "  Enter to confirm · Esc to exit",
]

// Variants are built from the words in the 2.1.333 binary (`Tye`, SessionOwnerDialog.swift's head),
// laid out the way the capture above lays them out.
private let ownerTitlePrefix = "This session belongs to another "
private let ownerKeptNote = "This session has held a conversation from an organization whose policy "
    + "disables using it outside that organization, so it can\u{2019}t be copied."
private func ownerAsk(differsBy: String = "account", started: String = "another account",
                      changeLogin: Bool = true, login: String = "albert6@bigdata.com.tw",
                      copy: Bool = true, note: String? = nil) -> [String] {
    var lines = ["  \(ownerTitlePrefix)\(differsBy)", "  Started as    \(started)",
                 "  \(changeLogin ? "Logged in as  " : "Using         ")\(login)"]
    if let note { lines.append("  \(note)") }
    lines.append("  ❯ Exit Claude Code")
    if changeLogin { lines.append("    Change login") }
    if copy { lines.append("    Copy to \(login) and continue") }
    return lines + ["  Enter to confirm · Esc to exit"]
}
private let ownerConfirm = [
    "  Copy this session to albert6@bigdata.com.tw?",
    "  Continuing this conversation in a new account shares its history, including the files that "
        + "Claude read, with that account.",
    "    Continue",
    "  ❯ Go Back",
]

/// What a pane `width` columns wide shows: every line cut into pieces that long.
private func wrapped(_ lines: [String], width: Int) -> [String] {
    lines.flatMap { line -> [String] in
        var rest = Substring(line), out: [String] = []
        while rest.count > width { out.append(String(rest.prefix(width))); rest = rest.dropFirst(width) }
        return out + [String(rest)]
    }
}

private let ownerRule = String(repeating: "─", count: 80)
private func ownerScreen(_ lines: [String]) -> String {
    (["⏺ Done. The board is updated.", ""] + [ownerRule] + lines).joined(separator: "\n") + "\n\n"
}
private let ownerComposerScreen = ([ "⏺ Resumed." , ownerRule, "❯ ", ownerRule,
                                     "  ⏵⏵ auto mode on (shift+tab to cycle)"]).joined(separator: "\n")

private let oldConversation = "073cce04-cc1a-488f-a210-d28525cf1ef8"
private let copyConversation = "55973faf-a986-47c9-ae47-05fa42a80973"
// 55973faf's first three lines, cut to the fields the Copy reading touches (accountUuid to 8).
private let copyHead = [
    #"{"type":"session-owner","accountUuid":"132bbbdb","via":"login","sessionId":"\#(copyConversation)"}"#,
    #"{"type":"attachment","sessionId":"\#(copyConversation)","forkedFrom":{"sessionId":"\#(oldConversation)","messageUuid":"d767e917-3db9-4138-87da-629f6f869b6e"}}"#,
    #"{"type":"attachment","sessionId":"\#(copyConversation)","forkedFrom":{"sessionId":"\#(oldConversation)","messageUuid":"d9fdb784-c1aa-4c5c-babc-6a176cdb0653"}}"#,
].joined(separator: "\n") + "\n"

func runOwnerDialogChecks() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-ownerdialog-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    func count(_ needle: String, in url: URL) -> Int {
        text(url).components(separatedBy: "\n").filter { $0.contains(needle) }.count
    }

    // MARK: - Reading the dialog

    // The lenient reader answers the stage and nothing else (its struct has no other field); what the
    // dialog says is proved by `ownerDialogProof` against the move's own accounts.
    #if TALLY_OWNER_DIFF
    OwnerDiff.scope = "dialog.static"
    #endif
    let toAlbert6 = OwnerCopyAccounts(from: nil, to: "albert6@bigdata.com.tw")
    let sample = ownerDialogScreen(ownerScreen(ownerDialogCaptured))
    let sampleProof = ownerDialogProof(ownerScreen(ownerDialogCaptured), accounts: toAlbert6)
    check("owner dialog: the 12-01 capture reads as the ask stage",
          sample?.stage == .ask)
    check("owner dialog: …proved for albert6, cursor on Exit, Copy among the rows",
          sampleProof == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit)))
    check("owner dialog: …and the capture alone, no border above it, reads and proves the same",
          ownerDialogScreen(ownerDialogCaptured.joined(separator: "\n")) == sample
              && ownerDialogProof(ownerDialogCaptured.joined(separator: "\n"), accounts: toAlbert6) == sampleProof)
    check("owner dialog: the screen gates call it a menu, under its own mark",
          sessionScreenMenuMark(ownerScreen(ownerDialogCaptured)) == ownerDialogMark
              && sessionScreenMenuOpen(ownerScreen(ownerDialogCaptured)))

    let organization = ownerScreen(ownerAsk(differsBy: "organization"))
    check("owner dialog: the organization title reads", ownerDialogScreen(organization)?.stage == .ask
              && ownerDialogProof(organization, accounts: toAlbert6)
                  == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit)))
    let using = ownerScreen(ownerAsk(changeLogin: false))
    check("owner dialog: `Using` in place of `Logged in as`, no Change login row",
          ownerDialogProof(using, accounts: toAlbert6) == .success(.ask(rows: [.exit, .copy], cursor: .exit)))
    let kept = ownerScreen(ownerAsk(copy: false, note: ownerKeptNote))
    check("owner dialog: no Copy row (can't be copied) still reads, and the proof says it cannot copy",
          ownerDialogScreen(kept)?.stage == .ask && ownerDialogProof(kept, accounts: toAlbert6) == .failure(.noCopy)
              && sessionScreenMenuMark(kept) == ownerDialogMark)
    let confirm = ownerDialogScreen(ownerScreen(ownerConfirm))
    check("owner dialog: the confirmation reads as its own stage, cursor on Go Back",
          confirm?.stage == .confirm
              && ownerDialogProof(ownerScreen(ownerConfirm), accounts: toAlbert6)
                  == .success(.confirm(rows: [.confirm, .back], cursor: .back))
              && sessionScreenMenuMark(ownerScreen(ownerConfirm)) == ownerDialogMark)
    // Claude Code 2.1.339, tmux capture 2026-12-08 (address replaced): no `─` rule above the dialog, the
    // echoed prompt `❯ …` above it. The cursor is the `❯` of the dialog, not the first `❯` on screen.
    let real339 = ["❯ reply with just the word ok", "⏺ ok", "✻ Worked for 1s",
                   String(repeating: "▔", count: 100)]
        + ownerConfirm.map { $0.replacingOccurrences(of: "albert6@bigdata.com.tw", with: "user@example.com") }
        + ["  Enter to confirm · Esc to cancel"]
    let realConfirm = ownerDialogScreen(real339.joined(separator: "\n"))
    check("owner dialog: the 2.1.339 confirmation with the echoed prompt above it has its cursor on Go Back",
          realConfirm?.stage == .confirm
              && ownerDialogProof(real339.joined(separator: "\n"),
                                  accounts: OwnerCopyAccounts(from: nil, to: "user@example.com"))
                  == .success(.confirm(rows: [.confirm, .back], cursor: .back)))
    // Claude Code 2.1.341 on draws its footers in lower case (2.1.340: `Enter to confirm · Esc to exit`).
    // Real tmux captures (address replaced); the lenient reader missed the ask footer's case, so no
    // window on 2.1.341 was ever seen standing on the dialog (input.log 2026-12-11 01:36Z, pid 65724).
    func realScreen(_ name: String) -> String {
        (try? String(contentsOfFile: "tests/supervisor/fixtures/\(name)", encoding: .utf8)) ?? ""
    }
    let real341 = realScreen("owner-dialog-ask-claude-2.1.341-2026-12-11.txt")
    let real345 = realScreen("owner-dialog-confirm-claude-2.1.345-2026-12-11.txt")
    let toMe = OwnerCopyAccounts(from: nil, to: "me@example.test")
    check("owner dialog: the real 2.1.341 ask screen (lower case footer) reads, proves, and is a menu to the gates",
          real341.contains("enter to confirm \u{b7} esc to exit") && ownerDialogScreen(real341)?.stage == .ask
              && ownerDialogProof(real341, accounts: toMe) == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit))
              && sessionScreenMenuMark(real341) == ownerDialogMark)
    check("owner dialog: the real 2.1.345 confirmation (lower case footer) reads and proves, cursor on Go Back",
          real345.contains("esc to cancel") && ownerDialogScreen(real345)?.stage == .confirm
              && ownerDialogProof(real345, accounts: toMe) == .success(.confirm(rows: [.confirm, .back], cursor: .back)))
    check("owner dialog: the ask footer's words are still required, only their case was loosened",
          ownerDialogScreen(real341.replacingOccurrences(of: "esc to exit", with: "esc to leave")) == nil)
    let longLogin = "albert6.someone.with.a.long.mailbox@bigdata.com.tw"
    for (name, lines) in [("60 columns", wrapped(ownerAsk(login: longLogin), width: 60)),
                          ("30 columns", wrapped(ownerDialogCaptured, width: 30))] {
        let narrow = ownerDialogScreen(ownerScreen(lines))
        check("owner dialog: a \(name) pane that wraps it still reads (the gates and the record)",
              narrow?.stage == .ask && sessionScreenMenuMark(ownerScreen(lines)) == ownerDialogMark)
    }
    // The press is stricter: a long login folded in two lines is still whole, a placeholder cut in two is not.
    check("owner dialog: …the 60 columns proof is whole (the login folded, both sides fenced by fixed words)",
          ownerDialogProof(ownerScreen(wrapped(ownerAsk(login: longLogin), width: 60)),
                           accounts: OwnerCopyAccounts(from: nil, to: longLogin))
              == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit)))
    check("owner dialog: …the 30 columns proof is not (`another account` is cut across two lines)",
          ownerDialogProof(ownerScreen(wrapped(ownerDialogCaptured, width: 30)), accounts: toAlbert6)
              == .failure(.source))
    let quoted = (ownerDialogCaptured + [ownerRule, "❯ ", ownerRule,
                                         "  ⏵⏵ auto mode on (shift+tab to cycle)"])
        .joined(separator: "\n")
    check("owner dialog: the same 7 lines quoted above a composer are not it",
          ownerDialogScreen(quoted) == nil && sessionScreenMenuMark(quoted) == nil
              && ownerDialogProof(quoted, accounts: toAlbert6) == .failure(.notDialog))
    check("owner dialog: the title alone, with nothing of the dialog under it, is not it",
          ownerDialogScreen(ownerScreen(["  This session belongs to another account"])) == nil
              && ownerDialogProof(ownerScreen(["  This session belongs to another account"]), accounts: toAlbert6)
                  == .failure(.notDialog))
    check("owner dialog: a composer is not it", ownerDialogScreen(ownerComposerScreen) == nil
              && sessionScreenMenuMark(ownerComposerScreen) == nil
              && ownerDialogProof(ownerComposerScreen, accounts: toAlbert6) == .failure(.notDialog))

    #if TALLY_OWNER_DIFF
    OwnerDiff.scope = "dialog.replay"
    #endif

    // MARK: - Every writer holds on it

    let at = ISO8601DateFormatter().date(from: "2026-12-01T09:38:40Z")!
    func probe(_ screen: String, log: URL, episode: UnsafeMutablePointer<ScreenMenuEpisode>,
               captures: UnsafeMutablePointer<Int>? = nil, now: Date = at) -> ScreenMenuProbe {
        ScreenMenuProbe(capture: { captures?.pointee += 1; return .text(screen) }) {
            settleScreenReading($0, elapsed: $1, episode: &episode.pointee, pid: "od", now: now, log: log)
        }
    }
    let episode = UnsafeMutablePointer<ScreenMenuEpisode>.allocate(capacity: 1)
    episode.initialize(to: ScreenMenuEpisode())
    defer { episode.deallocate() }
    let gateLog = dir.appendingPathComponent("gate.log")
    let onDialog = probe(ownerScreen(ownerDialogCaptured), log: gateLog, episode: episode)
    check("writers: the shared automatic gate holds on the dialog with an idle registry",
          automaticSessionInputHold(state: .idle, quiet: .quiet, turnEnded: true, keyboardIdle: true,
                                    relaunchPlanned: false, dialogPossible: onDialog.holds) == .dialog)
    check("writers: …and the reading is on the record under the dialog's mark",
          count("input=menu-open pid=od mark=owner-dialog", in: gateLog) == 1)
    var typed: [String] = []
    let offer = CapResumeState.Offer(at: at.addingTimeInterval(-30), conversation: oldConversation,
                                     line: "[tally] auto-resume: carry on")
    var cap = CapResumeState(offer: offer)
    let capLog = dir.appendingPathComponent("cap.log")
    let capTyped = applyCapResume(&cap, pid: "od", typedAlready: false, session: .idle, quiet: .quiet,
                                  turnEnded: { true }, keyboardIdle: true, relaunchPlanned: false,
                                  draftSuspected: false, waitingOnPerson: onDialog.holds,
                                  caughtUp: true, userTurnAt: nil, conversation: oldConversation,
                                  now: at, log: capLog,
                                  inject: { line, _ in typed.append(line); return .done })
    check("writers: cap-resume holds, armed, nothing typed",
          capTyped == nil && cap.isArmed && typed.isEmpty)
    var wake = RestartWakeState()
    let wakeLog = dir.appendingPathComponent("wake.log")
    let woke = applyRestartWake(&wake, pid: "od", candidate: offer, source: "roster",
                                launchedAt: at.addingTimeInterval(-30), noticeUUID: nil,
                                answeredAt: nil, typedAlready: false, session: .idle, quiet: .quiet,
                                turnEnded: { true }, keyboardIdle: true, relaunchPlanned: false,
                                draftSuspected: false, waitingOnPerson: onDialog.holds,
                                caughtUp: true, userTurnAt: nil, conversation: oldConversation,
                                now: at, log: wakeLog,
                                inject: { line, _ in typed.append(line); return .done })
    check("writers: restart-wake holds as blocked, nothing typed",
          woke == nil && wake.isArmed && typed.isEmpty
              && count("input=restart-wake-held reason=blocked", in: wakeLog) == 1)
    let supervisorSource = supervisorAllFiles()
    check("writers: the limit reset, cap resume, restart wake, overload, quota and host knocks all "
              + "take `dialogHeld`, which is the screen's `holds`",
          supervisorSource.components(separatedBy: "waitingOnPerson: dialogHeld").count - 1 == 6
              && supervisorSource.contains("var dialogHeld: Bool { dialogKnown || screenMenu.holds }"))

    // A requested line (`tally session send`), registry clear and registry naming a prompt.
    for (name, answerable) in [("no dialog known", false), ("a dialog it could answer", true)] {
        let key = "od-\(UUID().uuidString.prefix(8))"
        var input = SessionInputState(sessionKey: key, servedEpoch: 0, dir: dir)
        let sendLog = dir.appendingPathComponent("\(key).log")
        try? writeSessionInputRequest(SessionInputRequest(epoch: Int(at.timeIntervalSince1970 * 1000),
                                                          text: "hello"),
                                      sessionKey: key, dir: dir)
        let sendEpisode = UnsafeMutablePointer<ScreenMenuEpisode>.allocate(capacity: 1)
        sendEpisode.initialize(to: ScreenMenuEpisode())
        defer { sendEpisode.deallocate() }
        let screen = probe(ownerScreen(ownerDialogCaptured), log: sendLog, episode: sendEpisode)
        var sent: [String] = []
        applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { true },
                          keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                          waitingOnPerson: answerable, composerOnlyDialog: screen.holds,
                          menuOpen: { sessionInputMenuOpen(answerableDialog: answerable,
                                                           localDialog: false, probe: screen) },
                          dir: dir, log: sendLog, now: at,
                          inject: { line, _ in sent.append(line); return .done })
        check("writers: a requested line holds on the dialog (\(name))",
              sent.isEmpty && readSessionInputRequest(sessionKey: key, dir: dir) != nil
                  && count("input=held-menu ", in: sendLog) == 1)
    }

    // MARK: - The minute on the record, replayed on 12-01's clock

    let launch = ISO8601DateFormatter().date(from: "2026-12-01T09:38:10Z")!
    let blockedFrom = launch.addingTimeInterval(3)    // `held reason=blocked` at 09:38:13Z
    let dialogFrom = launch.addingTimeInterval(16)    // the dialog came up 16-19s in
    let move = OwnerDialogMove(conversation: oldConversation, from: "albert", to: "albert6")
    func replay(_ move: OwnerDialogMove?, until seconds: TimeInterval)
        -> (input: URL, handoff: URL, captures: Int, typed: [String]) {
        let input = dir.appendingPathComponent("replay-\(UUID().uuidString.prefix(6)).log")
        let handoff = dir.appendingPathComponent("handoff-\(UUID().uuidString.prefix(6)).log")
        let ep = UnsafeMutablePointer<ScreenMenuEpisode>.allocate(capacity: 1)
        ep.initialize(to: ScreenMenuEpisode())
        let reads = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        reads.initialize(to: 0)
        defer { ep.deallocate(); reads.deallocate() }
        var watch = OwnerDialogWatch(move: move, launchedAt: launch)
        var wake = RestartWakeState()
        var typed: [String] = []
        let armed = CapResumeState.Offer(at: launch, conversation: oldConversation,
                                         line: "[tally] Tally restarted Claude Code (cap).")
        for tick in stride(from: 0.0, through: seconds, by: 2) {
            let now = launch.addingTimeInterval(tick)
            let screen = now >= dialogFrom ? ownerScreen(ownerDialogCaptured) : ownerComposerScreen
            let tickProbe = probe(screen, log: input, episode: ep, captures: reads, now: now)
            let blocked = now >= blockedFrom
            applyRestartWake(&wake, pid: "13793", candidate: tick == 0 ? armed : nil,
                             source: "roster", launchedAt: launch, noticeUUID: nil, answeredAt: nil,
                             typedAlready: false, session: blocked ? .blocked : .working, quiet: .quiet,
                             // Mid-turn until the registry blocks, as 12-01 logged `held reason=turn`.
                             turnEnded: { blocked }, keyboardIdle: true, relaunchPlanned: false,
                             draftSuspected: false, waitingOnPerson: blocked || tickProbe.holds,
                             caughtUp: true, userTurnAt: nil, conversation: oldConversation,
                             now: now, log: input,
                             inject: { line, _ in typed.append(line); return .done })
            applyOwnerDialogWatch(&watch, waiting: blocked, probe: tickProbe, pid: "13793",
                                  now: now, log: input, handoffLog: handoff)
        }
        return (input, handoff, reads.pointee, typed)
    }
    let minute = replay(move, until: 90)
    check("replay 12-01: the dialog is seen once, at 09:38:26Z",
          count("2026-12-01T09:38:26Z pid=13793 input=owner-dialog-seen stage=ask conversation=073cce04 "
                    + "from=albert to=albert6", in: minute.input) == 1
              && count("owner-dialog-seen", in: minute.input) == 1)
    check("replay 12-01: a minute later it is on the record once, in input.log and handoff.log",
          count("2026-12-01T09:39:26Z pid=13793 input=owner-dialog-held after=60s stage=ask", in: minute.input) == 1
              && count("owner-dialog-held after=60s", in: minute.input) == 1
              && count("2026-12-01T09:39:26Z pid=13793 input=owner-dialog-held after=60s", in: minute.handoff) == 1)
    check("replay 12-01: nothing was typed the whole time", minute.typed.isEmpty)
    check("replay 12-01: each wait before the sighting is one probe line, nothing after it",
          count("input=owner-dialog-probe state=not-waiting conversation=073cce04 to=albert6", in: minute.input) == 1
              && count("input=owner-dialog-probe state=no-dialog conversation=073cce04 to=albert6", in: minute.input) == 1
              && count("owner-dialog-probe", in: minute.input) == 2)
    // The reader that does not know the screen is what 12-11 was: it must say so, not stay silent.
    let strange = ownerScreen(ownerDialogCaptured.map { $0.replacingOccurrences(of: "Exit Claude Code", with: "Leave") })
    let strangeLog = dir.appendingPathComponent("strange.log")
    let strangeEpisode = UnsafeMutablePointer<ScreenMenuEpisode>.allocate(capacity: 1)
    strangeEpisode.initialize(to: ScreenMenuEpisode())
    defer { strangeEpisode.deallocate() }
    var strangeWatch = OwnerDialogWatch(move: move, launchedAt: launch)
    for tick in stride(from: 4.0, through: ownerDialogSightingWindow + 4, by: 2) {
        let now = launch.addingTimeInterval(tick)
        let shown = ScreenMenuProbe(capture: { .text(strange) }) {
            settleScreenReading($0, elapsed: $1, episode: &strangeEpisode.pointee, pid: "od", now: now, log: strangeLog)
        }
        applyOwnerDialogWatch(&strangeWatch, waiting: true, probe: shown, pid: "od", now: now, log: strangeLog,
                              handoffLog: dir.appendingPathComponent("strange-handoff.log"))
    }
    check("watch: a screen it does not know is `no-dialog` once, then `window-closed` once, and never `seen`",
          count("owner-dialog-probe state=no-dialog", in: strangeLog) == 1
              && count("owner-dialog-probe state=window-closed", in: strangeLog) == 1
              && count("owner-dialog-seen", in: strangeLog) == 0)
    let early = replay(move, until: 50)
    check("replay 12-01: not before the minute is up",
          count("owner-dialog-seen", in: early.input) == 1 && count("owner-dialog-held", in: early.input) == 0)
    let sameAccount = replay(nil, until: 90)
    check("replay 12-01: a relaunch that kept its account reads no screen for it and says nothing",
          sameAccount.captures == 0 && count("owner-dialog", in: sameAccount.input) == 0
              && sameAccount.typed.isEmpty)
    var idle = OwnerDialogWatch(move: move, launchedAt: launch)
    check("watch: no read while the registry awaits nobody, nor past the sighting window",
          !idle.wantsScreen(waiting: false, now: launch.addingTimeInterval(20))
              && idle.wantsScreen(waiting: true, now: launch.addingTimeInterval(20))
              && !idle.wantsScreen(waiting: true, now: launch.addingTimeInterval(ownerDialogSightingWindow + 1)))
    _ = idle.observe(ownerDialogScreen(ownerDialogCaptured.joined(separator: "\n")), now: launch)
    check("watch: …but a dialog already seen is followed with or without the registry",
          idle.wantsScreen(waiting: false, now: launch.addingTimeInterval(ownerDialogSightingWindow + 1)))
    _ = idle.observe(nil, now: launch.addingTimeInterval(30))
    check("watch: a screen without it starts the count over",
          idle.seenAt == nil && idle.observe(ownerDialogScreen(ownerDialogCaptured.joined(separator: "\n")),
                                             now: launch.addingTimeInterval(80)) == .seen(.ask))

    var standing = OwnerDialogWatch(move: move, launchedAt: launch)
    let dialogNow = ownerDialogScreen(ownerDialogCaptured.joined(separator: "\n"))
    _ = standing.observe(dialogNow, now: launch.addingTimeInterval(10))
    check("watch: the alarm comes once, and the dialog is followed past it with no registry",
          standing.observe(dialogNow, now: launch.addingTimeInterval(80)) == .held(.ask)
              && standing.seenAt != nil
              && standing.wantsScreen(waiting: false, now: launch.addingTimeInterval(900))
              && standing.observe(dialogNow, now: launch.addingTimeInterval(100)) == nil)
    _ = standing.observe(nil, now: launch.addingTimeInterval(120))
    check("watch: …and once the screen is without it nothing is standing and nothing is sighted again",
          standing.seenAt == nil && !standing.wantsScreen(waiting: true, now: launch.addingTimeInterval(130)))

    // A herdr screen the core marked partial can show the dialog, and is never a screen to press a key on.
    let partialEpisode = UnsafeMutablePointer<ScreenMenuEpisode>.allocate(capacity: 1)
    partialEpisode.initialize(to: ScreenMenuEpisode())
    defer { partialEpisode.deallocate() }
    let partialLog = dir.appendingPathComponent("partial.log")
    let partialScreen = PaneReading.partial(ownerScreen(ownerDialogCaptured))
    let partialDialog = ScreenMenuProbe(capture: { partialScreen }) {
        settleScreenReading($0, elapsed: $1, episode: &partialEpisode.pointee, pid: "od",
                            now: launch.addingTimeInterval(20), log: partialLog)
    }
    var partialWatch = OwnerDialogWatch(move: move, launchedAt: launch)
    applyOwnerDialogWatch(&partialWatch, waiting: true, probe: partialDialog, pid: "od",
                          now: launch.addingTimeInterval(20), log: partialLog,
                          handoffLog: dir.appendingPathComponent("partial-handoff.log"))
    check("partial: a partial screen holds on the dialog, is no text, and the owner watch sees nothing",
          partialScreen.text == nil && partialDialog.verdict == .menu(ownerDialogMark) && partialDialog.holds
              && partialDialog.text == nil && count("owner-dialog-seen", in: partialLog) == 0
              && partialWatch.seenAt == nil)

    // MARK: - The offer follows the Copy

    let projects = dir.appendingPathComponent("projects")
    try? FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    func transcript(_ id: String, _ body: String) -> URL {
        let url = projects.appendingPathComponent("\(id).jsonl")
        try? body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    let copyFile = transcript(copyConversation, copyHead)
    check("copy: 55973faf's head says it was copied from 073cce04",
          transcriptCopiedFrom(copyFile) == oldConversation)
    let fresh = transcript("aaaaaaaa-0000-0000-0000-000000000000",
                           #"{"type":"session-owner","sessionId":"aaaaaaaa"}"# + "\n"
                               + #"{"type":"user","message":{"content":"see \"forkedFrom\":{\"sessionId\":\"073cce04-cc1a-488f-a210-d28525cf1ef8\""}}"# + "\n")
    check("copy: a new conversation that only quotes the mark is not a copy",
          transcriptCopiedFrom(fresh) == nil)
    check("copy: a head that does not open with session-owner is not a copy",
          transcriptCopiedFrom(head: Data(copyHead.components(separatedBy: "\n").dropFirst()
              .joined(separator: "\n").utf8)) == nil)

    func resume(follow: Bool, file: URL, conversation: String) -> (CapResumeState, URL, [String]) {
        var state = CapResumeState(offer: CapResumeState.Offer(at: at.addingTimeInterval(-60),
                                                               conversation: oldConversation,
                                                               line: "[tally] auto-resume: carry on"),
                                   nudgedConversation: oldConversation, nudges: [at.addingTimeInterval(-3_000)])
        let log = dir.appendingPathComponent("resume-\(UUID().uuidString.prefix(6)).log")
        if follow {
            followOwnerCopy(&state, conversation: conversation,
                            copiedFrom: { transcriptCopiedFrom(file) }, pid: "13793",
                            outcome: capResumeOutcome, now: at, log: log)
        }
        var lines: [String] = []
        applyCapResume(&state, pid: "13793", typedAlready: false, session: .idle, quiet: .quiet,
                       turnEnded: { true }, keyboardIdle: true, relaunchPlanned: false,
                       draftSuspected: false, waitingOnPerson: false, caughtUp: true,
                       userTurnAt: nil, conversation: conversation, now: at, log: log,
                       inject: { line, _ in lines.append(line); return .done })
        return (state, log, lines)
    }
    let before = resume(follow: false, file: copyFile, conversation: copyConversation)
    check("copy: without the follow, the 12-01 drop reproduces (other-conversation)",
          before.2.isEmpty && count("input=cap-resume-dropped reason=other-conversation", in: before.1) == 1)
    let after = resume(follow: true, file: copyFile, conversation: copyConversation)
    check("copy: with it, the offer is rebound to 55973faf and typed there",
          after.2 == ["[tally] auto-resume: carry on"]
              && count("input=cap-resume-rebound from=073cce04 to=55973faf", in: after.1) == 1
              && count("input=cap-resume ", in: after.1) == 1
              && count("cap-resume-dropped", in: after.1) == 0)
    check("copy: …and the budget moved with it", after.0.nudgedConversation == copyConversation
              && after.0.nudges.count == 2)
    let unrelated = resume(follow: true, file: fresh, conversation: "aaaaaaaa-0000-0000-0000-000000000000")
    check("copy: a window on a conversation that is no copy of it still drops the offer",
          unrelated.2.isEmpty && count("reason=other-conversation", in: unrelated.1) == 1
              && count("rebound", in: unrelated.1) == 0)

    var wakeCopy = RestartWakeState()
    wakeCopy.arm(CapResumeState.Offer(at: at.addingTimeInterval(-60), conversation: oldConversation,
                                      line: "[tally] Tally restarted Claude Code (cap)."),
                 child: at.addingTimeInterval(-60), notice: nil)
    let wakeCopyLog = dir.appendingPathComponent("wake-copy.log")
    var wakeTyped: [String] = []
    applyRestartWake(&wakeCopy, pid: "13793", candidate: nil, source: "roster",
                     launchedAt: at.addingTimeInterval(-60), noticeUUID: nil, answeredAt: nil,
                     typedAlready: false, session: .idle, quiet: .quiet, turnEnded: { true },
                     keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                     waitingOnPerson: false, caughtUp: true, userTurnAt: nil,
                     conversation: copyConversation, copiedFrom: { transcriptCopiedFrom(copyFile) },
                     now: at, log: wakeCopyLog,
                     inject: { line, _ in wakeTyped.append(line); return .done })
    check("copy: the restart wake follows it too",
          wakeTyped == ["[tally] Tally restarted Claude Code (cap)."]
              && count("input=restart-wake-rebound from=073cce04 to=55973faf", in: wakeCopyLog) == 1
              && count("restart-wake-dropped", in: wakeCopyLog) == 0)
    check("cap resume: the supervisor tells the door whether the dialog stands, and logs each wait",
          supervisorSource.contains("ownerDialogStanding: ownerDialog.seenAt != nil")
              && supervisorSource.contains("held: { noteCapResumeHold($0, last: &capHoldLogged, pid: supervisorPID) })"))
    check("copy: the supervisor follows before the cap resume door and hands the wake the reader",
          supervisorSource.contains("followOwnerCopy(&capResume, conversation: watcher.sessionID(for: \"send\"),")
              && supervisorSource.components(separatedBy: "copiedFrom: { watcher.file.flatMap(transcriptCopiedFrom) }")
                  .count - 1 == 2)
}
