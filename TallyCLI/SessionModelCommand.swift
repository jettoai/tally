import Foundation

// THE CLI HALF OF `tally session model`: what was asked, which session it is for, and the refusals
// that need no supervisor to answer. The menu driving is SessionModelPick.swift (supervisor side);
// the queueing, addressing and answer-waiting are `queueSessionLine`'s, shared with `send` and
// `clear`.
//
// WHY A VERB OF ITS OWN, next to `tally model`: that one pins a model for the session and RESTARTS
// the child to apply it, and writes nothing to the shared settings. This one changes the model of
// the running window in place, with no restart, through the menu's session-only key. Typing `/model
// <name>` into the window is the third way and the one to avoid: it makes the pick the default for
// every new session (SessionModelPick.swift).

/// What `tally session model` asks for. Pure to parse, so the grammar is testable.
struct SessionModelAsk: Equatable {
    var model: String
    /// nil leaves the level where the menu shows it.
    var effort: String?
    var session: String?
    var project: String?
    var provider: String?
    /// `--wait <seconds>` (1...60): how long to stay for the supervisor's answer; nil is the usual grace.
    var wait: Int? = nil
    /// `--json`: stdout carries one JSON line (SessionModelReport.swift) and the sentences go to stderr.
    var json = false
}

/// What one command line asks for, or nil when it is not a request this command can act on. The line
/// is read by the Rust grammar (rust/crates/session-send/src/grammar.rs): `--effort`, `--wait` (a whole
/// number of seconds in 1...60) and `--json` once each, then the shared address flags and exactly one
/// bare word, the model; `--target` is refused rather than dropped.
func sessionModelAsk(_ args: [String]) -> SessionModelAsk? {
    guard let line = sendGrammarParse(verb: .model, args: args), let model = line.word else { return nil }
    return SessionModelAsk(model: model, effort: line.effort, session: line.session, project: line.project,
                           provider: line.provider, wait: line.waitSecs.map { Int($0) }, json: line.json)
}

/// Why this cannot be asked for, or nil when it can. Asked BEFORE anything is written. The model is
/// a name as the menu shows it (`opus 4.8` has a space); the level must be one the menu's effort
/// row steps through.
func sessionModelProblem(_ ask: SessionModelAsk) -> String? {
    let name = ask.model.replacingOccurrences(of: " ", with: "-")
    guard isLaunchAxisValue(name), ask.model.utf8.count <= 64 else {
        return "\"\(ask.model)\" is not a model name (letters, digits, dot, underscore, colon, dash "
            + "and space only, no leading dash); nothing was queued"
    }
    if let effort = ask.effort, !sessionModelEffortLadder.contains(effort.lowercased()) {
        return "\"\(effort)\" is not an effort level the /model menu offers (pick one of "
            + "\(sessionModelEffortLadder.joined(separator: ", "))); nothing was queued"
    }
    return nil
}

/// Why a model pick cannot be queued for the session at `sessionKey`, or nil when it can: the
/// verdict and the sentence are the Rust crate's; this reads the provider and the version it needs.
func sessionModelQueueRefusal(sessionKey: String) -> String? {
    let version = readSessionState(pid: sessionKey)?.supervisorVersion
    return sendModelQueueRefusal(provider: sessionProviderName(sessionKey: sessionKey, dir: supervisorStateDir),
                                 sessionKey: sessionKey, since: sessionModelPickSince, version: version,
                                 atLeast: versionAtLeast(version, sessionModelPickSince))
}

/// Why a model pick is refused because the window is outside tmux, or nil when it is in tmux or the
/// record cannot say (the supervisor then decides, `sessionModelPickNoTmux`). Read off the target's
/// launch record, so it is asked before anything is written.
func sessionModelNoTmuxRefusal(sessionKey: String, dir: URL = supervisorStateDir,
                               isLive: ((pid_t) -> Bool)? = nil) -> String? {
    guard let record = SessionLaunchRecord.read(pid: sessionKey, dir: dir, isLive: isLive) else { return nil }
    let inTmux = sessionInTmux(record)
    return sendModelNoTmuxRefusal(sessionKey: sessionKey, provider: record.provider,
                                  tmuxKnown: inTmux != nil, inTmux: inTmux ?? false,
                                  herdrTerminal: record.herdrTerminal ?? "")
}

/// `tally session model <model> [--effort <level>] [--session <pid> | --project <dir-or-name>]
/// [--wait <seconds>] [--json]`.
func runSessionModel(args: [String]) -> Int32 {
    guard let ask = sessionModelAsk(args) else {
        warn(sessionModelUsage)
        return 2
    }
    guard ask.json else { return runSessionModel(ask, trace: nil) }
    // The trace routes every sentence the shared send path would print on stdout to stderr, so the
    // report is the only thing ever written to the real stdout.
    let trace = SessionLineTrace()
    trace.stdout = .stderr
    let code = runSessionModel(ask, trace: trace)
    if let report = sessionModelReport(
        code: code, trace: trace,
        doing: trace.sessionKey.flatMap { readSessionState(pid: $0)?.state }) {
        print(sessionModelReportLine(report))
    }
    return code
}

private func runSessionModel(_ ask: SessionModelAsk, trace: SessionLineTrace?) -> Int32 {
    if let problem = sessionModelProblem(ask) { return refuseLine(trace, .usage, problem) }
    // `--composer-only` is not optional here: with a dialog in front of the composer the `/model`
    // line would answer the dialog, and the menu keys after it would be keys into something else.
    var intent = SessionSendIntent(text: "/model", session: ask.session, project: ask.project,
                                   provider: ask.provider, composerOnly: true)
    // The window is chosen the way `send` chooses it (SessionSendBridge.swift): a directory, `--session`
    // and the session this runs inside all end in one handle, so a window replaced since it was listed
    // is refused (4) and one that cannot check a pin is refused (7) rather than typed into by its pid.
    if intent.project != nil {
        switch resolveSessionTarget(intent, sessions: liveSessionProjectCandidates()) {
        case .addressed(let addressed, _): intent = addressed
        case .refused(let refusal): return namedWindowRefusalExit(refusal, trace: trace)
        }
    }
    // A window that has exited is its own exit code (4), apart from the 3s above and from
    // `send`'s refusal of the same pid: a caller cannot tell a mistyped model from a dead window
    // by the message alone.
    if let named = intent.session, pid_t(named) != nil, namedSession(named) == .notRunning {
        return refuseLine(trace, .staleTarget, "session \(named) has exited, so there is no window to change. "
            + "`tally status --json` lists the sessions this machine is supervising. Nothing was queued.", exitCode: 4)
    }
    if intent.project == nil {
        switch resolveSessionWindow(intent, marker: .trusted(liveSessionMarker()),
                                    sessions: liveSessionProjectCandidates()) {
        case .addressed(let addressed, _): intent = addressed
        case .refused(let refusal): return namedWindowRefusalExit(refusal, trace: trace)
        }
    }
    return queueSessionLine(intent, requestIntent: sessionModelRequestIntent, model: ask.model,
                            effort: ask.effort?.lowercased(), waitFor: ask.wait.map(TimeInterval.init),
                            trace: trace)
}

let sessionModelUsage = """
usage: tally session model <model> [--effort <level>] [--session <pid> | --project <dir-or-name>] [--wait <seconds>] [--json]

Changes the model (and optionally the effort level) of ONE running Claude window, and of nothing
else: no restart, and the shared settings.json is not written. It opens that window's `/model` menu,
walks to the entry, adjusts the level and presses `s` (use this session only). `tally model` is the
other tool: it pins a model for a session and restarts it. Typing `/model <name>` through `tally
session send` is not this: Claude Code treats a typed pick as the new default for every session.

<model> is a name as the menu lists it, in any spelling that normalises to it: `fable`, `opus-4-8`,
`claude-fable-5-1`, `"opus 4.8"`, `default`. A bare family (`opus`) means the top-level entry of that
family; an older release needs its version. --effort is one of low, medium, high, xhigh, max; left
out, the level is not touched. The window must be in tmux or herdr (its screen is read with `tmux
capture-pane` or the herdr core's own socket), and the supervisor must be at least \(sessionModelPickSince); a
session in neither is refused with nothing typed (exit 7). Addressing and queueing are those of `tally session send`
(--composer-only is always on: a window with a dialog open is refused, nothing typed). Walking the
menu takes several seconds, longer for an entry under More models, and a send waits only
\(Int(sessionInputGraceSeconds))s: a pick that is not done by then is reported as queued (exit 0) and its outcome, with the menu
text of a refusal, is in ~/.tally/logs/input.log (grep `input=model-detail`).

--wait <seconds> (1 to 60) stays that long for the supervisor's answer instead: an idle window is
served on the next tick, so `--wait 30` reads the result back, and a window that is mid-turn is
reported queued when the time is up. From inside the window being changed it is refused (exit 3,
nothing queued) if it is longer than \(Int(sessionInputGraceSeconds))s, because the pick only runs after this turn ends. The request
holds the address for that long. --json prints ONE line on stdout and sends every sentence to
stderr: {"outcome":"set|queued|refused|failed|gone","code":<exit code>,"session":"<pid>",
"reason":"...","menuText":"...","supervisorOutcome":"..."}; menuText and supervisorOutcome appear
when the supervisor answered (menuText only for a refusal that had the menu open). Nothing is
printed for a usage error.

Exit codes: 0 set (or queued with nothing refusing it); 2 usage; 3 \(sendExitLegend(verb: .model)). Refusals that
changed nothing: no such entry, ambiguous name, no effort row, bad level, screen unreadable, Codex,
old supervisor;
4 that session has exited (no supervisor is running as that pid); 6 a dialog may stand in front of the composer;
7 the window is not in tmux, so nothing was typed; 1 something went wrong,
including a menu that saved the pick as the default (check settings.json). A refusal that comes
after the command has stopped waiting is in ~/.tally/logs/input.log, with the menu text.
"""
