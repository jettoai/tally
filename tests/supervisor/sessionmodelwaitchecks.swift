import Foundation

// `tally session model --wait <seconds> --json` (B-5881 package C): the grammar, the refusal from the
// session's own window, the truth table behind the JSON line, the menu text kept apart from the log
// line, and the result file that carries it.
//
// WHAT THIS CANNOT SHOW, said out loud: a run against a live window. `queueSessionLine` writes into
// the conversation it addresses, so what is pinned here is its ORDER OF BUSINESS (read off the
// source, as sessionsendchecks.swift does) and every pure function it calls.

private func waitSource(_ path: String) -> String {
    (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
}

/// A screen that is a conversation, then a /model menu once `/model` is typed, then a conversation
/// again once Esc has been pressed. It never answers a key by moving the cursor, so the walk fails at
/// "the menu did not redraw after a key" with the menu open: the one ending that must hand its text
/// back from BEFORE the Esc.
private final class MenuThenGoneScreen {
    var phase = 0
    func capture() -> String? {
        switch phase {
        case 0: return "> earlier prompt\nsome answer\n> "
        case 1: return waitMenu
        default: return "> earlier prompt\nsome answer\nafter escape\n> "
        }
    }
    /// A lone Esc is only an Esc once a gap of 0.15s passes with no `[` behind it (`slept`).
    var pendingEsc = false
    func push(_ byte: UInt8) -> Bool {
        pendingEsc = byte == 0x1B
        return true
    }
    func slept(_ seconds: TimeInterval) {
        if pendingEsc, seconds >= 0.15 { phase = 2; pendingEsc = false }
    }
    func inject() -> SessionInputInjection {
        phase = 1
        return .done
    }
}

private let waitMenu = """
   Select model
   Switch between Claude models. Your pick becomes the default for new sessions.
     1.  Default (recommended)  Sonnet 5.5 · Efficient for routine tasks
   ❯ 2.  Opus 5.5 ✔             For complex work and everyday tasks
     3.  Fable 5.2              For your toughest challenges
     ▸   More models
   ◐ Medium effort (default) ←/→ to adjust
   Enter to set as default · s to use this session only · Esc to cancel
"""

/// A pick against `MenuThenGoneScreen` whose `/model` line and keys go through ONE permit, with the
/// n-th byte of the line (`lineRefusedAt`) or of the walk's keys (`keyRefusedAt`) refused, 1-based.
private func writtenPick(lineRefusedAt: Int? = nil, keyRefusedAt: Int? = nil) -> SessionModelPickOutcome {
    let screen = MenuThenGoneScreen()
    var clock = 0.0, linePushes = 0, keyPushes = 0
    let permit = unrequestedWritePermit()
    let request = SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6,
                                      intent: sessionModelRequestIntent, composerOnly: true,
                                      model: "opus", effort: nil)
    return runSessionModelPick(
        request, capture: { screen.capture() },
        push: { byte in keyPushes += 1; return keyPushes != keyRefusedAt && screen.push(byte) },
        inject: {
            let plan = sessionInputInjectionPlan(text: "/model", draft: sessionInputDraftGuard(dialog: false, suspected: false),
                                                 gap: 0, pause: 0)
            let sink = TtyInjectSink(push: { _ in linePushes += 1; return linePushes != lineRefusedAt }, code: { EPERM })
            let line = runSessionInputPlan(plan, sink: sink, permit: permit, sleep: { _ in })
            if line == .done { _ = screen.inject() }
            return line
        },
        settings: nil, permit: permit, sleep: { clock += $0; screen.slept($0) },
        now: { Date(timeIntervalSince1970: 1_800_000_000 + clock) })
}

func runSessionModelWaitChecks() {
    // MARK: - W-1 The grammar
    check("W-1: --wait takes whole seconds from 1 to 60, --json is a bare flag",
          sessionModelAsk(["opus", "--wait", "30"])?.wait == 30
              && sessionModelAsk(["opus", "--wait", "1"])?.wait == 1
              && sessionModelAsk(["opus", "--wait", "60"])?.wait == 60
              && sessionModelAsk(["opus", "--json"])?.json == true
              && sessionModelAsk(["--json", "--wait", "30", "--effort", "high", "opus", "--session", "5"])
                  == SessionModelAsk(model: "opus", effort: "high", session: "5", wait: 30, json: true))
    check("W-1: a wait out of range, not a number, valueless or repeated is a usage error",
          sessionModelAsk(["opus", "--wait", "0"]) == nil && sessionModelAsk(["opus", "--wait", "61"]) == nil
              && sessionModelAsk(["opus", "--wait", "-3"]) == nil
              && sessionModelAsk(["opus", "--wait", "abc"]) == nil
              && sessionModelAsk(["opus", "--wait", "2.5"]) == nil
              && sessionModelAsk(["opus", "--wait"]) == nil
              && sessionModelAsk(["opus", "--wait", "--json"]) == nil
              && sessionModelAsk(["opus", "--wait", "5", "--wait", "6"]) == nil)
    check("W-1: a repeated --json is a usage error",
          sessionModelAsk(["opus", "--json", "--json"]) == nil)
    check("W-1: the old spellings parse exactly as before, with no wait and no json",
          sessionModelAsk(["fable"]) == SessionModelAsk(model: "fable")
              && sessionModelAsk(["fable", "--effort", "high", "--session", "412"])
                  == SessionModelAsk(model: "fable", effort: "high", session: "412")
              && sessionModelAsk(["fable"])?.wait == nil && sessionModelAsk(["fable"])?.json == false)

    // MARK: - W-2 The refusal from the session's own window
    check("W-2: a wait above the grace from the session itself is refused; every other case is not",
          sessionModelSelfWaitRefused(wait: 30, ownSession: true)
              && !sessionModelSelfWaitRefused(wait: 30, ownSession: false)
              && !sessionModelSelfWaitRefused(wait: 6, ownSession: true)
              && !sessionModelSelfWaitRefused(wait: nil, ownSession: true)
              && sessionModelSelfWaitRefused(wait: 7, ownSession: true))
    let selfSaid = sessionModelSelfWaitRefusal(sessionKey: "55")
    check("W-2: the sentence names the session, says to drop --wait, and says nothing was queued",
          selfSaid.contains("55") && selfSaid.contains("drop --wait") && selfSaid.contains("Nothing was queued")
              && sessionModelSelfWaitExitCode == 3)

    // MARK: - W-3 The refusal is asked before anything is swept, cleared or written
    let command = waitSource("TallyCLI/SessionInputCommand.swift")
    let body = command.range(of: "func queueSessionLine(").map { String(command[$0.lowerBound...]) } ?? ""
    let addressed = body.range(of: "switch addressedSessionKey(")
    let selfWait = body.range(of: "sessionModelSelfWaitRefused(wait: waitFor")
    let selfReturn = body.range(of: "exitCode: sessionModelSelfWaitExitCode)")
    let swept = body.range(of: "sweepDeadSessionRequests(dir: sessionInputDir)")
    // The husk answer is cleared inside the one locked publish (`enqueue_vacant`), so the publish is the last step.
    let written = body.range(of: "try queuePinnedRequest(request")
    check("W-3: the self-wait refusal comes after the address resolves and before sweep, clear and publish",
          [addressed, selfWait, selfReturn, swept, written].allSatisfy { $0 != nil }
              && addressed!.lowerBound < selfWait!.lowerBound && selfWait!.lowerBound < selfReturn!.lowerBound
              && selfReturn!.lowerBound < swept!.lowerBound && swept!.lowerBound < written!.lowerBound
              && !body.contains("clearSessionInputResult(sessionKey: sessionKey)"))
    check("W-3: it is decided from the marker, as `ownSession` is, and the wait is the caller's own",
          body.contains("ownSession: marker.adopted(sessionKey) != nil)")
              && body.contains("sessionInputRequestSeconds(waitFor: waitFor, noQueue: intent.noQueue)"))
    check("W-3: the trace carries the answer and the shared path never touches stdout",
          body.contains("reportLineEnding(.answered(result), sessionKey: sessionKey, trace: trace)")
              && !body.contains("dup2(") && !body.contains("fflush("))
    let modelCommand = waitSource("TallyCLI/SessionModelCommand.swift")
    let jsonRun = modelCommand.range(of: "guard ask.json else")
        .map { String(modelCommand[$0.lowerBound...]) } ?? ""
    let routeAt = jsonRun.range(of: "trace.stdout = .stderr")
    let runAt = jsonRun.range(of: "runSessionModel(ask, trace: trace)")
    let printAt = jsonRun.range(of: "print(sessionModelReportLine(report))")
    check("W-3: --json routes the shared path's stdout sentences to stderr through the trace, runs it, and only then prints (no dup2)",
          [routeAt, runAt, printAt].allSatisfy { $0 != nil }
              && routeAt!.lowerBound < runAt!.lowerBound && runAt!.lowerBound < printAt!.lowerBound
              && !jsonRun.contains("dup2("))

    // MARK: - W-4 The truth table
    func answered(_ word: String, detail: String? = nil, menu: String? = nil) -> SessionLineTrace {
        let trace = SessionLineTrace()
        trace.sessionKey = "77"
        let result = SessionInputResult(epoch: 1, outcome: word, detail: detail, waitSeconds: nil, menuText: menu)
        _ = reportLineEnding(.answered(result), sessionKey: "77", trace: trace)
        return trace
    }
    func row(_ code: Int32, _ trace: SessionLineTrace, warning: String? = nil) -> SessionModelReport? {
        // A refusal records its own ending where it is decided; a bare run records none.
        if let warning, trace.end == nil { trace.end = .refused(kind: .targetUnavailable, message: warning); trace.said = warning }
        return sessionModelReport(code: code, trace: trace)
    }
    let bare = SessionLineTrace()
    check("W-4: a usage error has no report", row(2, bare) == nil)
    check("W-4: a refusal before anything was resolved is refused, with the sentence it warned with, and no session",
          row(3, bare, warning: "\"x\" is not a model name\nsecond line")?.outcome == "refused"
              && row(3, bare, warning: "\"x\" is not a model name\nsecond line")?.reason == "\"x\" is not a model name"
              && row(3, bare)?.session == nil && row(3, bare)?.supervisorOutcome == nil)
    check("W-4: the tmux refusal from the CLI is refused with code 7 and no supervisor word",
          row(7, bare, warning: "session 5 runs outside tmux")?.outcome == "refused"
              && row(7, bare, warning: "x")?.code == 7 && row(7, bare, warning: "x")?.supervisorOutcome == nil)
    check("W-4: a window that has exited is gone, a failed write is failed",
          row(4, bare, warning: "session 5 has exited")?.outcome == "gone"
              && row(1, bare, warning: "cannot write")?.outcome == "failed")
    let queued = SessionLineTrace()
    queued.sessionKey = "77"
    let queuedReport = sessionModelReport(code: 0, trace: queued, doing: "working")
    check("W-4: a wait that ran out is queued, says what the window is doing, and is not the skew note",
          queuedReport?.outcome == "queued" && queuedReport?.code == 0 && queuedReport?.session == "77"
              && queuedReport?.reason.contains("working") == true
              && queuedReport?.reason.contains("skew") == false && queuedReport?.supervisorOutcome == nil)
    // S4: a pick left queued behind a busy turn is not known to have written nothing: the caller left, the window has not answered.
    let leftTrace = SessionLineTrace()
    leftTrace.sessionKey = "77"
    leftTrace.end = .leftQueued
    check("S4: a queued pick reports written unknown, whether its exit recorded the queueing or recorded nothing",
          sessionModelReport(code: 0, trace: leftTrace, doing: "working")?.written == "unknown"
              && queuedReport?.written == "unknown")
    let s4Line = sessionModelReport(code: 0, trace: leftTrace, doing: "working").map(sessionModelReportLine) ?? ""
    check("S4 real model report line: \(s4Line)", s4Line.contains("\"outcome\":\"queued\"") && s4Line.contains("\"written\":\"unknown\""))
    check("S4 CONTROL: a refusal that recorded itself reports written nothing, and an answered pick what the supervisor said",
          row(3, SessionLineTrace(), warning: "refused")?.written == "nothing"
              && row(0, answered("model-set"))?.written == "whole")
    let set = row(0, answered("model-set", detail: "Opus 5.5 with high effort"))
    check("W-4: model-set is set, carries the supervisor's word and no menu text",
          set?.outcome == "set" && set?.code == 0 && set?.supervisorOutcome == "model-set"
              && set?.menuText == nil && set?.session == "77" && set?.reason.contains("model set") == true)
    for word in ["refused-model-missing", "refused-model-screen", "refused-expired", "refused-not-reporting",
                 "refused-too-long"] {
        check("W-4: \(word) is refused with the word kept",
              row(3, answered(word))?.outcome == "refused" && row(3, answered(word))?.supervisorOutcome == word)
    }
    check("W-4: a dialog in front of the composer is refused with code 6",
          row(6, answered("refused-dialog"))?.outcome == "refused" && row(6, answered("refused-dialog"))?.code == 6)
    check("W-4: the supervisor's tmux refusal is refused with code 7",
          row(7, answered("refused-model-no-tmux"))?.outcome == "refused"
              && row(7, answered("refused-model-no-tmux"))?.supervisorOutcome == "refused-model-no-tmux")
    check("W-4: a pick saved as the default, and a terminal that refused the write, are failed",
          row(1, answered("model-saved-default"))?.outcome == "failed"
              && row(3, answered("failed-tty"))?.outcome == "failed"
              && row(3, answered("failed-tty"))?.supervisorOutcome == "failed-tty")
    let unknown = row(3, answered("refused-from-the-future"))
    check("W-4: a word this build does not know is failed, and is copied as it was written",
          unknown?.outcome == "failed" && unknown?.supervisorOutcome == "refused-from-the-future"
              && unknown?.reason.contains("refused-from-the-future") == true)
    let multi = row(3, answered("refused-model-missing", detail: "no entry named \"x\"\nentries seen:\n1. a",
                                menu: "Select model\n1. a"))
    check("W-4: the reason keeps only the first line of the detail and the menu text rides apart",
          multi?.reason.contains("\n") == false && multi?.reason.contains("no entry named") == true
              && multi?.reason.contains("entries seen") == false && multi?.menuText == "Select model\n1. a")
    let line = multi.map(sessionModelReportLine) ?? ""
    check("W-4: the line is one line of JSON with sorted keys, and it parses back to the same fields",
          !line.contains("\n") && line.hasPrefix("{\"code\":3,\"menuText\":")
              && (try? JSONSerialization.jsonObject(with: Data(line.utf8))) is [String: Any]
              && (((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["outcome"]
                  as? String) == "refused")
    check("W-4: a field with nothing to say is left out rather than null",
          !(row(3, bare, warning: "x").map(sessionModelReportLine) ?? "").contains("null")
              && !(row(3, bare, warning: "x").map(sessionModelReportLine) ?? "").contains("menuText"))

    // MARK: - W-5 The menu text is what the screen showed BEFORE Esc
    let screen = MenuThenGoneScreen()
    var clock = 0.0
    let request = SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6,
                                      intent: sessionModelRequestIntent, composerOnly: true,
                                      model: "opus", effort: nil)
    let outcome = runSessionModelPick(
        request, capture: { screen.capture() }, push: { screen.push($0) }, inject: { screen.inject() },
        settings: nil, sleep: { clock += $0; screen.slept($0) }, now: { Date(timeIntervalSince1970: 1_800_000_000 + clock) })
    check("W-5: the refusal is the walk failing with the menu open, and the menu was closed afterwards",
          outcome.outcome == .refusedModelScreen && outcome.detail?.contains("did not redraw") == true
              && outcome.detail?.contains("menu-closed=true") == true && screen.phase == 2)
    check("W-5: its menuText is the menu as it was before the Esc, not the screen after it",
          outcome.menuText?.contains("Select model") == true && outcome.menuText?.contains("Opus 5.5") == true
              && outcome.menuText?.contains("after escape") == false
              && outcome.detail?.hasSuffix(outcome.menuText ?? "?") == true)
    let pickSource = waitSource("TallyCLI/SessionModelPick.swift")
    let bailSource = pickSource.range(of: "func bail(")
        .flatMap { start in pickSource.range(of: "\n    }\n", range: start.lowerBound ..< pickSource.endIndex)
            .map { String(pickSource[start.lowerBound ..< $0.upperBound]) } } ?? ""
    let shownAt = bailSource.range(of: "let shown = lastText == base")
    let closeAt = bailSource.range(of: "closeOurMenu()")
    check("W-5: `bail` reads the text before it closes the menu, and takes no extra screen read",
          shownAt != nil && closeAt != nil && shownAt!.lowerBound < closeAt!.lowerBound
              && !bailSource.contains("capture()") && !bailSource.contains("press("))
    let setSource = pickSource.range(of: "return finish(.modelSet,")
        .map { String(pickSource[$0.lowerBound...].prefix(260)) } ?? ""
    check("W-5: a pick that was set carries no menu text, and a missing-model refusal none either",
          !setSource.isEmpty && !setSource.contains("menuText")
              && SessionModelPickOutcome(outcome: .modelSet, detail: "x", typed: true).menuText == nil)

    // MARK: - W-6 The result file
    let withMenu = SessionInputResult(epoch: 9, outcome: "refused-model-screen", detail: "d", waitSeconds: 30,
                                      menuText: "Select model\n1. a")
    let roundTrip = sessionInputData(withMenu).flatMap { try? JSONDecoder().decode(SessionInputResult.self, from: $0) }
    check("W-6: a result with menu text survives a round trip", roundTrip == withMenu)
    let legacy = Data(#"{"epoch":4,"outcome":"submitted","detail":"x","waitSeconds":6}"#.utf8)
    let legacyResult = try? JSONDecoder().decode(SessionInputResult.self, from: legacy)
    check("W-6: a result written before the field decodes, with no menu text",
          legacyResult?.epoch == 4 && legacyResult?.menuText == nil)
    check("W-6: a result with no menu text writes no key for it, so an older CLI reads the same bytes",
          !(sessionInputData(SessionInputResult(epoch: 1, outcome: "model-set", detail: nil, waitSeconds: 6))
              .map { String(decoding: $0, as: UTF8.self) } ?? "").contains("menuText"))
    let tick = waitSource("TallyCLI/SessionInputTick.swift")
    check("W-6: the supervisor's tick copies the pick's menu text into the answer it writes",
          tick.contains("menuText = picked.menuText") && tick.contains("waitSeconds: request.waitSeconds,")
              && tick.contains("menuText: menuText, waitEvidence: waitEvidence"))
    // MARK: - W-7 What the pick left behind is the one permit's state (B-5936)
    let refusedLine = writtenPick(lineRefusedAt: 1)
    check("W-7: `/model` refused at its first byte left nothing",
          refusedLine.typed && refusedLine.written == .nothing)
    let cutLine = writtenPick(lineRefusedAt: 3)
    check("W-7: `/model` refused part-way left part of a line",
          cutLine.written == .partial)
    let refusedKey = writtenPick(keyRefusedAt: 1)
    check("W-7: the first walking key refused at its first byte: `/model` plus Return went out whole, so whole",
          refusedKey.written == .whole && refusedKey.detail?.contains("did not redraw") == true)
    let cutKey = writtenPick(keyRefusedAt: 2)
    check("W-7: a walking key refused at its SECOND byte is a cut key, which only one shared permit sees: partial",
          cutKey.written == .partial && cutKey.detail?.contains("did not redraw") == true)
    check("W-7: a pick refused before anything was typed reports nothing",
          sessionModelPickNoTmux(environment: [:])?.written == .nothing)
    let pickSource7 = waitSource("TallyCLI/SessionModelPick.swift")
    check("W-7: the pick makes one permit and gives it to `/model` and to every key",
          pickSource7.contains("let permit = unrequestedWritePermit()")
              && pickSource7.contains("injectSessionInput(\"/model\", draft: draft, permit: permit)")
              && pickSource7.contains("pressUnrequestedKey(key, gap: gap, push: push, permit: permit, sleep: sleep)"))
    // MARK: - W-8 The cleanup Esc does not depend on the shared permit's deadline (B-5936)
    /// The shared permit's window is `windowMs` (0: already past its deadline); `/model` is typed by the
    /// screen itself, so only the walk's keys and the cleanup Esc meet the permit.
    func pickWithSharedPermit(windowMs: UInt32) -> (SessionModelPickOutcome, pushes: Int, menuOpen: Bool) {
        let screen = MenuThenGoneScreen()
        var clock = 0.0, pushes = 0
        let request = SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6,
                                          intent: sessionModelRequestIntent, composerOnly: true,
                                          model: "opus", effort: nil)
        let out = runSessionModelPick(
            request, capture: { screen.capture() },
            push: { pushes += 1; return screen.push($0) }, inject: { screen.inject() },
            settings: nil, permit: sendNativePermit(windowMs: windowMs),
            sleep: { clock += $0; screen.slept($0) },
            now: { Date(timeIntervalSince1970: 1_800_000_000 + clock) })
        return (out, pushes, screen.phase == 1)
    }
    let live = pickWithSharedPermit(windowMs: 60_000)
    check("W-8: control, a live shared permit: the walk fails, the cleanup Esc goes out and closes the menu",
          live.0.detail?.contains("menu-closed=true") == true && !live.menuOpen && live.pushes >= 1)
    let spent = pickWithSharedPermit(windowMs: 0)
    check("W-8: a shared permit past its deadline still lets the cleanup Esc out: menu closed, one Esc pushed",
          spent.0.detail?.contains("menu-closed=true") == true && !spent.menuOpen && spent.pushes == 1)
    check("W-8: a spent shared permit wrote nothing, so the pick reports `/model`'s whole line; a cut walking key stays partial (W-7)",
          spent.0.written == .whole)
    let cleanupSource = pickSource.range(of: "func closeOurMenu(")
        .map { String(pickSource[$0.lowerBound...].prefix(900)) } ?? ""
    check("W-8: closeOurMenu presses its Esc through a permit of its own",
          cleanupSource.contains("permit: unrequestedWritePermit()") && !cleanupSource.contains("press("))
    let injectSource = waitSource("TallyCLI/SessionInput.swift") + waitSource("TallyCLI/SessionInputPin.swift")
        + waitSource("TallyCLI/SessionInputTick.swift") + waitSource("TallyCLI/ClaudeNativeMessage.swift")
    check("W-7: no writer or the tick asks the permit for a byte count: only its state",
          !injectSource.contains("bytesOut()") && !injectSource.contains("var pressed"))
}
