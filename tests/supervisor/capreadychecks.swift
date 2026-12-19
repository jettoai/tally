import Foundation

// THE CAP RESUME'S READINESS RULES AND THE DIALOG'S FIRST LOOK (B-5936, TallyCLI/CapResumeReady.swift,
// SessionOwnerDialogWatch.swift). Two real failures are replayed as tick sequences at the end: 12-08
// 03:45:17Z (60 minutes) and 12-11 01:36:38Z (33 minutes), both a moved conversation whose child never
// reported (`notReporting`) with the ownership dialog standing first. Expected values are literals
// taken from the brief, never computed by the code under test.

func runCapReadyChecks() {
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("capready-\(UUID().uuidString.prefix(6))")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    func acct(_ id: String) -> Snapshot.Account {
        Snapshot.Account(id: id, provider: "claude", label: "Claude \(id)", launchHome: "/tmp/\(id)",
                         sessionRemaining: 40, weeklyRemaining: 40, modelRemaining: 0,
                         sessionResetsAt: wall.addingTimeInterval(3 * 3600),
                         weeklyResetsAt: wall.addingTimeInterval(90 * 3600),
                         modelResetsAt: wall.addingTimeInterval(90 * 3600), modelWindowName: "fable",
                         resetCreditsAvailable: nil, isStale: false, error: nil)
    }
    let armedConversation = "abc"
    func armed() -> CapResumeState {
        var state = CapResumeState()
        state.arm(reason: "cap", fresh: false, cappedAt: wall, answeredAt: nil, conversation: armedConversation,
                  from: acct("A"), to: acct("B"), personTurnAt: nil, caughtUp: true)
        return state
    }
    let line = capResumeMessage(from: acct("A"), to: acct("B"))
    let rule = String(repeating: "─", count: 60)
    let empty = "⏺ Resumed\n\n\(rule)\n❯ \n\(rule)\n  ⏵⏵ auto mode on (shift+tab to cycle)"
    let draft = "⏺ Resumed\n\n\(rule)\n❯ half a sente\n\(rule)\n  ⏵⏵ auto mode on (shift+tab to cycle)"
    let halfFrame = "⏺ Resumed\n\(rule)\n❯ "
    let permission = "⏺ Bash(rm -rf x)\n  Do you want to proceed?\n  ❯ 1. Yes\n    2. No\n\n  Esc to cancel"
    let ownerAsk = "  This session belongs to another account\n  Started as    another account\n"
        + "  Logged in as  b@x.com\n  ❯ Exit Claude Code\n    Change login\n    Copy to b@x.com and continue\n\n  Esc to exit"

    /// One tick of the station. `injected` counts the writes it attempted.
    final class Run { var injected = 0; var log: URL
        init(_ log: URL) { self.log = log } }
    func newRun() -> Run { Run(dir.appendingPathComponent("in-\(UUID().uuidString.prefix(6)).log")) }
    func tick(_ state: inout CapResumeState, _ run: Run, at t: TimeInterval, session: SupervisedState = .unknown,
              screen: String?, dialog: Bool = false, child: Int32 = 7, age: TimeInterval = 60,
              keyboardIdle: Bool = true, draftSuspected: Bool = false, userTurnAt: Date? = nil,
              answeredAt: Date? = nil, conversation: String? = armedConversation, wallRules: Bool = true,
              write: SessionInputInjection = .done, blind: Bool = false, ownerDialog: Bool = false) -> String? {
        applyCapResume(&state, pid: "9", typedAlready: false, session: session, quiet: .quiet,
                       turnEnded: { false }, keyboardIdle: keyboardIdle, relaunchPlanned: false,
                       draftSuspected: draftSuspected, waitingOnPerson: dialog, caughtUp: true,
                       userTurnAt: userTurnAt, conversation: conversation, now: wall.addingTimeInterval(t),
                       ownerDialogStanding: ownerDialog, wallRules: wallRules, blind: blind, child: child, childAge: age, answeredAt: answeredAt,
                       composerScreen: { screen }, log: run.log, stamped: { wall.addingTimeInterval(t) },
                       inject: { _, _ in run.injected += 1; return write })
    }
    func logText(_ run: Run) -> String { (try? String(contentsOf: run.log, encoding: .utf8)) ?? "" }

    // MARK: - 1b. An empty composer lifts `notReporting`, and only that

    var s = armed()
    var run = newRun()
    check("cap ready: with no screen the child that never reported is still waited for",
          tick(&s, run, at: 10, screen: nil) == nil && run.injected == 0 && s.isArmed)
    s = armed(); run = newRun()
    check("cap ready: an empty composer seen once is not yet stable",
          tick(&s, run, at: 10, screen: empty) == nil && run.injected == 0)
    check("cap ready: the same empty composer 2 seconds later types the line, once",
          tick(&s, run, at: 12, screen: empty) == line && run.injected == 1 && !s.isArmed)
    check("cap ready: …and the next tick types nothing more",
          tick(&s, run, at: 14, screen: empty) == nil && run.injected == 1)

    for (name, screen) in [("a half-drawn frame", halfFrame), ("a permission box", permission),
                           ("a draft in the composer", draft), ("the ownership dialog", ownerAsk)] {
        s = armed(); run = newRun()
        _ = tick(&s, run, at: 10, screen: screen)
        check("cap ready: \(name) never lifts the hold",
              tick(&s, run, at: 20, screen: screen) == nil && run.injected == 0 && s.isArmed)
    }
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty)
    check("cap ready: a stable empty composer with a suspected draft still holds",
          tick(&s, run, at: 12, screen: empty, draftSuspected: true) == nil && run.injected == 0)
    check("cap ready: …and with somebody typing",
          tick(&s, run, at: 14, screen: empty, keyboardIdle: false) == nil && run.injected == 0)
    check("cap ready: …and with a dialog the registry or screen probe holds",
          tick(&s, run, at: 16, screen: empty, dialog: true) == nil && run.injected == 0)
    check("cap ready: …and once all of them clear it types",
          tick(&s, run, at: 18, screen: empty) == line && run.injected == 1)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty, age: 10)
    check("cap ready: a child under 30 seconds old is not trusted on a screen that may be the last one's",
          tick(&s, run, at: 12, screen: empty, age: 12) == nil && run.injected == 0)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty, child: 7)
    check("cap ready: evidence read off another child does not count for this one",
          tick(&s, run, at: 12, screen: empty, child: 8) == nil && run.injected == 0)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty)
    check("cap ready: a screen that changes in between starts the stability count over",
          tick(&s, run, at: 11, screen: draft) == nil && tick(&s, run, at: 12, screen: empty) == nil
              && run.injected == 0)
    s = armed(); run = newRun()
    check("cap ready: the old rules are untouched without wallRules (no screen is read, no lift)",
          tick(&s, run, at: 10, screen: empty, wallRules: false) == nil
              && tick(&s, run, at: 12, screen: empty, wallRules: false) == nil && run.injected == 0)
    var restartOffer = CapResumeState(offer: .init(at: wall, conversation: armedConversation, line: "x"))
    run = newRun()
    check("cap ready: an offer that is not a wall's keeps the drop at the end of its life, wall rules or not",
          tick(&restartOffer, run, at: capResumeLife + 1, screen: empty) == nil && !restartOffer.isArmed
              && logText(run).contains("input=cap-resume-dropped reason=expired"))

    // MARK: - 1b. Past its life the offer is kept

    s = armed(); run = newRun()
    check("cap ready: past its life a wall's offer is pending, not dropped, and says why",
          tick(&s, run, at: capResumeLife + 1, screen: nil) == nil && s.isArmed
              && s.offer?.pendingAt == wall.addingTimeInterval(capResumeLife + 1)
              && logText(run).contains("input=cap-resume-pending reason=notReporting"))
    check("cap ready: pending is said once",
          tick(&s, run, at: capResumeLife + 3, screen: nil) == nil
              && logText(run).components(separatedBy: "cap-resume-pending").count == 2)
    _ = tick(&s, run, at: 2 * capResumeLife + 100, screen: empty)
    check("cap ready: safe evidence far past TWICE the life still types the line",
          tick(&s, run, at: 2 * capResumeLife + 102, screen: empty) == line && run.injected == 1)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty)
    _ = tick(&s, run, at: capResumeLife + 1, screen: empty, draftSuspected: true)
    check("cap ready: an offer that expires while a draft is suspected is pending, and types at the next safe tick",
          run.injected == 0 && s.offer?.pendingAt != nil && logText(run).contains("reason=drafting")
              && tick(&s, run, at: capResumeLife + 3, screen: empty) == line)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty)
    _ = tick(&s, run, at: capResumeLife + 1, screen: empty)
    check("cap ready: even on a fully safe tick the expiry only marks pending (newer evidence is needed), then types",
          run.injected == 0 && logText(run).contains("cap-resume-pending reason=none")
              && tick(&s, run, at: capResumeLife + 3, screen: empty) == line)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: capResumeLife + 1, screen: nil, child: 7)
    check("cap ready: pending is bound to its child; another child drops it",
          tick(&s, run, at: capResumeLife + 3, screen: empty, child: 8) == nil && !s.isArmed
              && logText(run).contains("input=cap-resume-dropped reason=other-child"))
    s = armed(); run = newRun()
    _ = tick(&s, run, at: capResumeLife + 1, screen: nil)
    check("cap ready: a prompt of the person's own ends a pending offer",
          tick(&s, run, at: capResumeLife + 3, screen: empty,
               userTurnAt: wall.addingTimeInterval(capResumeLife + 2)) == nil && !s.isArmed
              && logText(run).contains("reason=user-turn"))
    s = armed(); run = newRun()
    _ = tick(&s, run, at: capResumeLife + 1, screen: nil)
    check("cap ready: another conversation in the window ends a pending offer",
          tick(&s, run, at: capResumeLife + 3, screen: empty, conversation: "zzz") == nil && !s.isArmed
              && logText(run).contains("reason=other-conversation"))
    s = armed(); run = newRun()
    _ = tick(&s, run, at: capResumeLife + 1, screen: nil)
    check("cap ready: an answer from before the wall does not end it",
          tick(&s, run, at: capResumeLife + 3, screen: nil,
               answeredAt: wall.addingTimeInterval(-5)) == nil && s.isArmed)
    check("cap ready: the conversation answering on its own after the wall ends it, even before the pending mark",
          tick(&s, run, at: capResumeLife + 5, screen: nil,
               answeredAt: wall.addingTimeInterval(capResumeLife)) == nil && !s.isArmed
              && logText(run).contains("reason=answered"))

    // MARK: - B-5936 C and D: what an offer does the moment it is past its life
    // C: the wall at +0, the conversation answered itself at +1800.5, the first tick past the life at +1801.
    s = armed(); run = newRun()
    check("cap ready C: answered at +1800.5 s, first tick past the life: dropped as answered, nothing typed, never pending",
          tick(&s, run, at: capResumeLife + 1, screen: nil, answeredAt: wall.addingTimeInterval(capResumeLife + 0.5)) == nil
              && !s.isArmed && run.injected == 0 && logText(run).contains("reason=answered")
              && !logText(run).contains("cap-resume-pending"))
    s = armed(); run = newRun()
    check("cap ready C: answered at +600 s while a draft held it until the life ran out: answered, not pending",
          tick(&s, run, at: 700, screen: nil, draftSuspected: true, answeredAt: wall.addingTimeInterval(600)) == nil
              && tick(&s, run, at: capResumeLife + 1, screen: nil, draftSuspected: true,
                      answeredAt: wall.addingTimeInterval(600)) == nil
              && !s.isArmed && run.injected == 0 && logText(run).contains("reason=answered")
              && !logText(run).contains("cap-resume-pending"))
    s = armed(); run = newRun()
    check("cap ready C control: within its life an answer at +600 s changes nothing, the line is typed",
          tick(&s, run, at: 1000, session: .idle, screen: nil, answeredAt: wall.addingTimeInterval(600)) == line
              && run.injected == 1)
    // D: past its life with the conversation not located: pending, bound to the child of that tick.
    s = armed(); run = newRun()
    check("cap ready D: +1801 s with no conversation located, child 7: pending, bound to 7, reason=unlocated",
          tick(&s, run, at: capResumeLife + 1, screen: nil, child: 7, conversation: nil) == nil && s.isArmed
              && s.pendingChild == 7 && s.offer?.pendingAt != nil && logText(run).contains("reason=unlocated"))
    check("cap ready D: …then child 8 locates to the same conversation at +1803 s: other-child, nothing typed",
          tick(&s, run, at: capResumeLife + 3, session: .idle, screen: nil, child: 8) == nil && !s.isArmed
              && run.injected == 0 && logText(run).contains("reason=other-child"))
    s = armed(); run = newRun()
    check("cap ready D control: within its life an unlocated window is still just waited for",
          tick(&s, run, at: 100, screen: nil, conversation: nil) == nil && s.isArmed && s.offer?.pendingAt == nil
              && !logText(run).contains("cap-resume-pending"))

    // D, another child with nobody located: the offer was bound to child 7, so child 8 ends it (the located
    // case above ends the same way); waiting on an unlocated window would hold it until a person typed.
    s = armed(); run = newRun()
    check("cap ready D: +1801 s, child 7, no conversation: pending, bound to 7",
          tick(&s, run, at: capResumeLife + 1, screen: nil, child: 7, conversation: nil) == nil && s.isArmed && s.pendingChild == 7)
    check("cap ready D: …child 8 at +1803 s, still no conversation: dropped as other-child, nothing typed",
          tick(&s, run, at: capResumeLife + 3, session: .idle, screen: nil, child: 8, conversation: nil) == nil && !s.isArmed
              && run.injected == 0 && logText(run).contains("cap-resume-dropped") && logText(run).contains("reason=other-child"))

    // MARK: - B-5936 D18: a registry that says `idle` still gets its composer read
    // Only a draft PLAINLY read holds; the registry word is `idle` in every case here.
    s = armed(); run = newRun()
    check("cap ready D18: registry idle and a draft sitting in the composer: held, nothing typed",
          tick(&s, run, at: 10, session: .idle, screen: draft) == nil && tick(&s, run, at: 12, session: .idle, screen: draft) == nil
              && run.injected == 0 && s.isArmed)
    check("cap ready D18: …the draft cleared, the next tick types the line, once",
          tick(&s, run, at: 14, session: .idle, screen: empty) == line && run.injected == 1)
    let draftB = draft.replacingOccurrences(of: "half a sente", with: "another draft")
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, session: .idle, screen: draft)
    check("cap ready D18: the same draft holds for 15 minutes from its first reading and is let through after",
          tick(&s, run, at: 10 + sessionInputDraftLife - 1, session: .idle, screen: draft) == nil && run.injected == 0
              && tick(&s, run, at: 10 + sessionInputDraftLife + 1, session: .idle, screen: draft) == line && run.injected == 1)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, session: .idle, screen: draft)
    _ = tick(&s, run, at: 500, session: .idle, screen: draftB)
    check("cap ready D18: a draft whose words changed starts the 15 minutes over",
          tick(&s, run, at: 10 + sessionInputDraftLife + 1, session: .idle, screen: draftB) == nil && run.injected == 0
              && tick(&s, run, at: 500 + sessionInputDraftLife + 1, session: .idle, screen: draftB) == line)
    // The same words in the new child's composer are a new draft: child 7 read it at +10, child 8 at +911
    // with no tick between, so the old clock alone (901 s) would let the line through.
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, session: .idle, screen: draft, child: 7)
    check("cap ready D18: the same draft under a new child is timed again: at +911 s still held, nothing typed",
          tick(&s, run, at: 911, session: .idle, screen: draft, child: 8) == nil && run.injected == 0 && s.isArmed)
    check("cap ready D18: …past the wall's life it is pending for child 8 and still nothing typed",
          tick(&s, run, at: 1810, session: .idle, screen: draft, child: 8) == nil && run.injected == 0 && s.pendingChild == 8)
    check("cap ready D18: …child 8's own 900 s are up at +1811 s: typed once, and the offer ends",
          tick(&s, run, at: 1811, session: .idle, screen: draft, child: 8) == line && run.injected == 1 && !s.isArmed)
    for (name, screen) in [("no screen", nil), ("an empty prompt", empty), ("a permission box", permission),
                           ("a half-drawn frame", halfFrame), ("a running turn", "\(empty)\n  esc to interrupt · ctrl+t")] as [(String, String?)] {
        s = armed(); run = newRun()
        check("cap ready D18: registry idle and \(name) is not a draft, the line is typed as before",
              tick(&s, run, at: 10, session: .idle, screen: screen) == line && run.injected == 1)
    }

    // MARK: - 1b. What a write that did not land does to the offer

    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: empty)
    check("cap ready: a write that put no byte on the terminal (.held) keeps the offer and the budget",
          tick(&s, run, at: 12, screen: empty, write: .held) == nil && s.isArmed && s.nudges.isEmpty
              && run.injected == 1)
    check("cap ready: …held is said once, not once a tick",
          tick(&s, run, at: 14, screen: empty, write: .held) == nil
              && logText(run).components(separatedBy: "held-input").count == 2)
    check("cap ready: …and the next safe tick types it, exactly once more",
          tick(&s, run, at: 16, screen: empty) == line && !s.isArmed && run.injected == 3
              && tick(&s, run, at: 18, screen: empty) == nil && run.injected == 3)
    for (name, write): (String, SessionInputInjection) in
        [("an uncertain write", .uncertain(.partial)), ("a failed write", .failed(5, .partial))] {
        s = armed(); run = newRun()
        _ = tick(&s, run, at: 10, screen: empty)
        _ = tick(&s, run, at: 12, screen: empty, write: write)
        check("cap ready: \(name) spends the offer and is never retyped",
              !s.isArmed && tick(&s, run, at: 14, screen: empty) == nil && run.injected == 1)
    }
    run = newRun()
    var oldRule = CapResumeState(offer: .init(at: wall, conversation: armedConversation, line: "x"))
    _ = tick(&oldRule, run, at: 10, session: .idle, screen: empty, wallRules: false, write: .held)
    check("cap ready: without wall rules a held write spends the offer as before", !oldRule.isArmed)

    // MARK: - 1b. Across a self-update exec

    var pending = armed()
    pending.markPending(at: wall.addingTimeInterval(capResumeLife + 1), child: 7)
    let carried = encodeCapResume(pending).flatMap(decodeCapResume)
    check("cap ready: a pending wall offer survives the resupervise flag",
          carried?.offer?.capWall == true && carried?.offer?.pendingAt == pending.offer?.pendingAt
              && carried?.offer?.line == line)
    let oldFlag = decodeCapResume(#"{"at":1800000000,"conversation":"abc","line":"x"}"#)
    check("cap ready: a flag a build without these keys wrote reads as an ordinary offer",
          oldFlag?.offer?.capWall == false && oldFlag?.offer?.pendingAt == nil)
    run = newRun()
    var carriedState = carried!
    _ = tick(&carriedState, run, at: capResumeLife + 100, screen: empty, child: 11)
    check("cap ready: …and the new process binds it to its own child and types on safe evidence",
          carriedState.pendingChild == 11
              && tick(&carriedState, run, at: capResumeLife + 102, screen: empty, child: 11) == line)
    check("cap ready: a key a reader does not know is ignored, which is how a build before these two reads the new flag",
          decodeCapResume(#"{"at":1800000000,"conversation":"abc","line":"x","unknownKey":true}"#)?.offer?.line == "x")

    // MARK: - The two failures, replayed as ticks every 2 seconds (the replayer only reads screens)

    // 12-11 01:36:38Z: handoff, the child never reported (.unknown), the ownership dialog stood, a person
    // pressed Copy after 33 minutes. Here the dialog is pressed at +25 s (applyOwnerCopy, tested in
    // ownercopychecks); the replay asserts what the resume does from then on.
    for (name, standsFor): (String, TimeInterval) in [("12-11 01:36:38Z", 25), ("12-08 03:45:17Z", 25)] {
        s = armed(); run = newRun()
        var typedAt: TimeInterval?
        for t in stride(from: 4.0, through: 2 * capResumeLife + 600, by: 2) {
            let shown = t < standsFor ? ownerAsk : empty
            // the child came up at +4 s, so its age is t - 4, and the dialog stands as the wiring reports it
            if tick(&s, run, at: t, screen: shown, dialog: t < standsFor, age: t - 4, ownerDialog: t < standsFor) != nil,
               typedAt == nil { typedAt = t }
            if typedAt != nil { break }
        }
        // The only write is the station's own line: this loop has no way to press a key.
        check("cap ready replay \(name): the line is typed once, within 10 s of the dialog going",
              typedAt.map { $0 - standsFor <= 10 && $0 >= standsFor } == true && run.injected == 1 && !s.isArmed)
    }
    // The same timeline where the dialog is pressed only after TWICE the life: the offer is still typed.
    s = armed(); run = newRun()
    var typedLate: TimeInterval?
    let standsLong = 2 * capResumeLife + 60
    for t in stride(from: 4.0, through: standsLong + 60, by: 20) {
        let shown = t < standsLong ? ownerAsk : empty
        if tick(&s, run, at: t, screen: shown, dialog: t < standsLong, age: t - 4, ownerDialog: t < standsLong) != nil,
           typedLate == nil { typedLate = t }
    }
    check("cap ready replay: a dialog that stands past twice the life still gets the line once it clears",
          typedLate != nil && typedLate! >= standsLong && run.injected == 1)

    // MARK: - 1a. The dialog is looked for from the start, waiting or not

    let launchAt = Date(timeIntervalSince1970: 1_800_100_000)
    let move = OwnerDialogMove(conversation: "073cce04-cc1a-488f-a210-d28525cf1ef8", from: "unknown", to: "b@x.com")
    final class Counter { var reads = 0 }
    /// Ticks of 2 s on a screen script; returns the watch and how many screens were read.
    func look(_ watch: OwnerDialogWatch, upTo end: TimeInterval, pane: Bool = true,
              waiting: (TimeInterval) -> Bool = { _ in false }, screen: @escaping (TimeInterval) -> String)
        -> (watch: OwnerDialogWatch, reads: Int, seenAt: TimeInterval?) {
        var w = watch
        let counter = Counter()
        var episode = ScreenMenuEpisode()
        var seen: TimeInterval?
        let log = dir.appendingPathComponent("look-\(UUID().uuidString.prefix(6)).log")
        for t in stride(from: 2.0, through: end, by: 2) {
            let now = launchAt.addingTimeInterval(t)
            let probe = ScreenMenuProbe(capture: { counter.reads += 1; return .text(screen(t)) }) {
                settleScreenReading($0, elapsed: $1, episode: &episode, pid: "9", now: now, log: log)
            }
            applyOwnerDialogWatch(&w, waiting: waiting(t), pane: pane, probe: probe, pid: "9", now: now,
                                  log: log, handoffLog: log)
            if seen == nil, w.seenAt != nil { seen = t }
        }
        return (w, counter.reads, seen)
    }
    let blank = "⏺ Resumed.\n"
    let fresh = OwnerDialogWatch(move: move, launchedAt: launchAt)
    let early = look(fresh, upTo: 60) { $0 >= 16 ? ownerAsk : blank }
    check("first look: a dialog drawn at 16 s is seen at 16 s although the registry never said waiting",
          early.seenAt == 16)
    check("first look: with no pane to verify nothing is read",
          look(fresh, upTo: 60, pane: false) { _ in ownerAsk }.reads == 0)
    check("first look: a child with no move is never read",
          look(OwnerDialogWatch(move: nil, launchedAt: launchAt), upTo: 60) { _ in ownerAsk }.reads == 0)
    let lateDialog = look(fresh, upTo: 200) { $0 >= 150 ? ownerAsk : blank }
    check("first look: past 120 s without waiting a dialog is not looked for (the old 300 s window needs waiting)",
          lateDialog.seenAt == nil)
    check("first look: …but with waiting true the old window finds it",
          look(fresh, upTo: 200, waiting: { $0 >= 150 }) { $0 >= 150 ? ownerAsk : blank }.seenAt == 150)
    let proven = look(fresh, upTo: 110) { _ in empty }
    check("first look: an empty composer read after 30 s stops the reading (one read before it, none after)",
          proven.watch.composerProven && proven.reads <= 16)
    check("first look: …an empty composer read before 30 s proves nothing (the last child's frame may still be up)",
          !look(fresh, upTo: 28) { _ in empty }.watch.composerProven)
    check("first look: …and a draft or half frame proves nothing",
          !look(fresh, upTo: 100) { _ in draft }.watch.composerProven
              && !look(fresh, upTo: 100) { _ in halfFrame }.watch.composerProven)
    let afterProof = look(proven.watch, upTo: 20) { _ in ownerAsk }
    check("first look: once proven it reads no more without waiting, but waiting brings the old rule back",
          afterProof.reads == 0 && look(proven.watch, upTo: 20, waiting: { _ in true }) { _ in ownerAsk }.reads > 0)
    let standing = look(fresh, upTo: 200) { $0 >= 100 ? ownerAsk : blank }
    check("first look: a dialog on record at 100 s is still followed (and alarmed) past the 120 s window",
          standing.seenAt == 100 && standing.watch.seenAt != nil && standing.watch.alarmed)

    // MARK: - Real 2.1.345 screens, and a footer that never stands still

    func fixture(_ name: String) -> String {
        (try? String(contentsOfFile: "tests/supervisor/fixtures/\(name)", encoding: .utf8)) ?? ""
    }
    let realIdle = fixture("menu-footer-claude-2.1.345-composer-idle-2026-12-11.txt")
    check("real screens: the idle composer fixture is there to be read", realIdle.contains("Try \"how does"))
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: realIdle)
    check("real screens: the idle 2.1.345 composer (placeholder prompt, 3-line footer) lifts the hold once stable",
          tick(&s, run, at: 12, screen: realIdle) == line && run.injected == 1)
    for (name, file) in [("draft", "menu-footer-claude-2.1.345-composer-draft-2026-12-11.txt"),
                         ("model menu", "menu-footer-claude-2.1.345-model-2026-12-11.txt"),
                         ("rewind menu", "menu-footer-claude-2.1.345-rewind-2026-12-11.txt"),
                         ("owner dialog ask", "owner-dialog-ask-claude-2.1.341-2026-12-11.txt"),
                         ("owner dialog confirm", "owner-dialog-confirm-claude-2.1.345-2026-12-11.txt")] {
        s = armed(); run = newRun()
        let real = fixture(file)
        _ = tick(&s, run, at: 10, screen: real)
        check("real screens: the \(name) never lifts the hold", !real.isEmpty
              && tick(&s, run, at: 20, screen: real) == nil && run.injected == 0)
    }
    // A titled upper rule, a no-break space after the prompt, a 7-line footer whose clock changes every tick.
    func titled(_ clock: Int) -> String {
        "⏺ done\n\(rule) 修正登入流程 ─\n❯\u{a0}\n\(rule)\n  status \(clock)\n  tasks \(clock + 1)\n  a\n  b\n  c\n  d\n  e \(clock)"
    }
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: titled(1))
    check("real screens: a titled frame, U+00A0 and a 7-line footer that changes each tick is stable after 2 s",
          tick(&s, run, at: 12, screen: titled(2)) == line && run.injected == 1)
    s = armed(); run = newRun()
    _ = tick(&s, run, at: 10, screen: titled(1))
    check("real screens: …but a change above the lower rule starts the count over",
          tick(&s, run, at: 12, screen: titled(2).replacingOccurrences(of: "done", with: "other")) == nil
              && run.injected == 0)

    // MARK: - A window with no readable pane, in its first two minutes, is held as a dialog

    s = armed(); run = newRun()
    check("blind: a reported child whose pane cannot be read is held as blocked, nothing typed",
          tick(&s, run, at: 20, session: .idle, screen: nil, blind: true) == nil && run.injected == 0 && s.isArmed)
    check("blind: the same child with a readable pane (or past the window) types",
          tick(&s, run, at: 22, session: .idle, screen: nil, blind: false) == line && run.injected == 1)
    check("blind: the window is pane missing AND child age at most 120 s",
          capResumeBlind(pane: false, childAge: 119) && !capResumeBlind(pane: false, childAge: 121)
              && !capResumeBlind(pane: true, childAge: 5))
}
