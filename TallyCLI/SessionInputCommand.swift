import Foundation

// ASKING FOR IT: the CLI half of `tally session send`, split from SessionInput.swift (which keeps
// the supervisor-side decision) exactly as ModelCommand.swift is split from SessionModel.swift.
// This side decides WHAT WAS ASKED, addresses it to a session and waits for the answer; that side
// decides what a poll tick does about one; SessionInputRequest.swift is the channel between them.
//
// `session` IS A NAMESPACE RATHER THAN A COMMAND, and it is opened here with one verb in it. The
// second (`session renew`: end this child and start a fresh one, re-picking the account) is a
// different act on the same subject, and putting the first under a bare top-level name would leave
// the second either homeless or misfiled.
//
// IT QUEUES RATHER THAN WAITS, which is the thing to understand before changing anything here.
// `tally account` and `tally model` return the instant the file is on disk; this one stays a few
// seconds, because a session that is already idle is served on the next tick and that answer is
// worth catching - and then it says the line is queued and leaves. Waiting for delivery is a
// deadlock when the target is the session the command runs in (the command is a tool call, an
// unfinished tool call is an open turn, and a session mid-turn is precisely what the supervisor
// will not type into), and it is a lie waiting to happen when it is not: a request may sit queued
// behind a turn for `sessionInputQueuedLife`, so a caller that gave up before then would report
// "nobody answered" about a line that is pending and healthy. SessionSendWait.swift carries the
// measurements and every wording.

/// What `tally session send` asks for. Pure to parse, so the grammar is testable.
///
/// NO FLAG SAYS WHETHER TO PRESS RETURN, because there is nothing to decide: a send types the text
/// and sends it, always (SessionInputRequest.swift argues why the half that stops in the composer
/// was the useless half). What the grammar carries is therefore the text, and which session it is
/// for.
struct SessionSendIntent: Equatable {
    /// The text to send. May be empty, which is a request to press Return alone.
    var text: String
    /// A session named on the command line rather than found. nil is the ordinary case: the session
    /// this command is running inside.
    var session: String?
    /// A directory whose one supervised session is meant, resolved to a pid before anything is
    /// written (SessionProjectAddress.swift, which states why a checkout rather than a repository).
    var project: String?
    /// Which provider's session in that directory, when it holds more than one kind.
    var provider: String?
    /// `--no-queue`: a line that is not typed within the wait is withdrawn rather than queued
    /// (`SessionInputRequest.life` says why a caller wants that).
    var noQueue: Bool = false
    /// `--composer-only`: the line is meant for the composer and for nothing standing in front of
    /// it. At the instant it would be typed, a session that may have a dialog open (a permission
    /// request, a plan approval, an open question) refuses it with no byte written rather than
    /// letting it answer that dialog (`sessionInputComposerOnlyRefusal`).
    var composerOnly: Bool = false
    /// `--target <address>`: one window's short address (`t7`), resolved to its supervisor pid first.
    var target: String?
    /// `--target` was typed on the command line. Kept after `--target` is spent into a window, because only a
    /// line sent to an explicitly named window may be the first prompt of a window with no conversation yet.
    var explicitTarget: Bool = false
    /// Set by `runSessionSend` when the window said it is open to one first prompt and this line is it: the line
    /// goes into the first-prompt slot (CodexFirstPrompt.swift) and is a `--no-queue` line in every other respect.
    var firstPrompt: Bool = false
    /// `--json`: the result as one versioned document on stdout (SessionSendBridge.swift).
    var json: Bool = false
    /// The window `--target` or `--project` resolved to, re-checked before anything is typed (SessionInputPin.swift).
    var pin: SessionInputPin?
    /// The one window `--target` or `--project` chose (SessionSendBridge.swift). Set together with `pin`
    /// and `session`; the supervisor to queue to, the wait slot and a native frame's conversation are
    /// read off it, never looked up by pid again.
    var window: ResolvedSendWindow?
    /// `--wait [--timeout <seconds>]`: after the line is sent, wait for the turn THAT line started to
    /// end (SessionSendTurnWait.swift). The seconds are one deadline for queueing, receipt and turn.
    /// nil is the ordinary send, whose behaviour and output are exactly what they were before.
    var waitSeconds: Int?
    /// `--result-text` (with `--wait` only): a `completed` document also carries the answer of the turn it judged.
    var resultText: Bool = false
    /// Set only by `runSendWaitingForTurn` on the line it queues: the supervisor writes the evidence of
    /// its Return onto the receipt (`SessionWaitEvidence`). Never parsed from the command line.
    var awaitsTurn: Bool = false
}

/// What one command line asks for, or nil when it asks for something this command cannot act on.
///
/// TEXT IS ONE ARGUMENT. A second bare word is a usage error rather than a join, because the two
/// readings differ by exactly the whitespace the shell ate and there is no answer that is safe to
/// guess at - the same rule `modelIntent` states about its own two words.
///
/// NO TEXT AT ALL IS A REQUEST, not an error: press Return and type nothing, which is how a prompt
/// sitting on its default gets answered. It used to be spelled `--submit` with no text; the flag is
/// gone, so the shape that means it is the absence of an argument.
///
/// `--` ENDS THE FLAGS, so text that begins with a dash can still be sent (`tally session send --
/// --help` sends those six characters). Without it such text is refused rather than guessed at,
/// because every other reading makes a flag this command does not know into content. That rule and
/// the address flags around it are the Rust grammar's (rust/crates/session-send/src/grammar.rs), shared
/// with the verbs that message or retarget the session these words name.
func sessionSendIntent(_ args: [String]) -> SessionSendIntent? {
    sendGrammarParse(verb: .session, args: args).map(sessionSendIntent)
}

/// The request one accepted line (`Session` or `Provider` verb) asks for.
func sessionSendIntent(_ line: FfiGrammarLine) -> SessionSendIntent {
    SessionSendIntent(text: line.word ?? "", session: line.session, project: line.project, provider: line.provider,
                      noQueue: line.noQueue, composerOnly: line.composerOnly, target: line.target, json: line.json,
                      waitSeconds: line.waitSecs.map { Int($0) }, resultText: line.resultText)
}

/// Why this cannot be asked for, or nil when it can. Pure, and asked BEFORE anything is written, so
/// a refused value never reaches a request file.
func sessionSendProblem(_ intent: SessionSendIntent) -> String? {
    sendLineLengthProblem(text: intent.text, maxBytes: UInt32(sessionInputMaxBytes))
}

/// `tally session send [<text>] [--session <pid> | --project <dir> [--provider claude|codex]]`:
/// type into a supervised session's own terminal and press Return.
func runSessionSend(args: [String]) -> Int32 {
    guard let intent = sessionSendIntent(args) else {
        return reportSendUsage(args, usage: sessionSendUsage, transport: "type", verb: .session)
    }
    return runSessionSend(intent)
}

/// One request, sent. THE ONE PATH BOTH SPELLINGS TAKE, which is the whole of what makes `tally
/// send <provider>` a spelling rather than a second command: by here the grammar has already said
/// what was asked for, and nothing below can tell which of the two said it
/// (SessionSendVerb.swift).
///
/// `requiredProvider` is the one thing the top-level spelling carries that the other cannot: the
/// kind of session it named. It is checked at the far end of the addressing, where there is a
/// session key to check it against.
func runSessionSend(_ intent: SessionSendIntent, requiredProvider: String? = nil) -> Int32 {
    var intent = intent
    intent.explicitTarget = intent.target != nil
    var target: SendTarget?
    // A DIRECTORY OR AN ADDRESS BECOMES A PID HERE, and nowhere after this line is there anything
    // left to tell a `--project` or `--target` send from a `--session` one: the roster is asked only
    // where one was named (it costs a scan), and a refusal to name one session is a refusal to send
    // (resolved in SessionSendBridge.swift, decided by the Rust crate; ambiguity exits 8, not 3).
    if intent.project != nil || intent.target != nil {
        switch resolveSessionTarget(intent, sessions: liveSessionProjectCandidates(),
                                    requiredProvider: requiredProvider) {
        case .addressed(let addressed, let found):
            intent = addressed
            target = found
        case .refused(let refusal):
            return reportSendRefusal(refusal, json: intent.json, transport: "type")
        }
    } else {
        // `--session` and the session this command runs inside are chosen the same way (SessionSendBridge.swift).
        switch resolveSessionWindow(intent, marker: .trusted(liveSessionMarker()),
                                    sessions: liveSessionProjectCandidates(), requiredProvider: requiredProvider) {
        case .addressed(let addressed, let found):
            intent = addressed
            target = found
        case .refused(let refusal):
            return reportSendRefusal(refusal, json: intent.json, transport: "type")
        }
    }
    // THE FIRST PROMPT OF A FRESH CODEX WINDOW is the one line a window with no conversation can still take
    // (CodexFirstPrompt.swift): a plain line, to a window the caller named with `--target`, that its supervisor
    // says is open. It is decided here, where the window was just chosen, and travels as a `--no-queue` line:
    // short life, withdrawn when it is not taken.
    if intent.explicitTarget, intent.waitSeconds == nil, intent.pin != nil, let key = intent.session {
        switch sendFirstPromptAdmission(pid: key, dir: supervisorStateDir.path, text: intent.text, explicitTarget: true) {
        case .admit:
            intent.firstPrompt = true
            intent.noQueue = true
        case .refused(let refusal):
            return reportSendRefusal(SendRefusal(refusal), json: intent.json, transport: "type")
        case .notFirst:
            break
        }
    }
    // A WAITING SEND is its own path: it holds the window's one wait slot, reads the provider's own
    // record from before the line goes in, and answers with what became of the turn.
    if intent.waitSeconds != nil {
        return runSendWaitingForTurn(intent, target: target, requiredProvider: requiredProvider)
    }
    // NO INTENT, which is this command's whole promise: the bytes named are the bytes typed, and
    // nothing the supervisor finds in them earns it a decision (SessionClear.swift argues why the
    // verb that DOES decide is a different verb).
    guard intent.json else {
        return queueSessionLine(intent, requestIntent: nil, requiredProvider: requiredProvider)
    }
    return runTypedSendAsJson(intent, target: target, requiredProvider: requiredProvider)
}

/// The whole seconds a request carries for a wait that is a fraction of one: rounded UP, because the
/// request has only whole seconds and a floor turned a wait of 0.4 s into `life` 0, a line already
/// expired at the first tick that never typed (`tally send --wait --timeout 1`). `deadlineMs` still caps
/// the write, so rounding up cannot type later than the caller's own deadline.
/// `wait` is how long the caller itself stays, unrounded; `waitSeconds` and `lifeSeconds` are what the request carries.
func sessionInputRequestSeconds(waitFor: TimeInterval?, noQueue: Bool)
    -> (wait: TimeInterval, waitSeconds: Int, lifeSeconds: Int?) {
    let life = waitFor ?? sessionInputGraceSeconds
    let wait = noQueue ? life + sessionInputNoQueueGrace : life
    return (wait, Int(wait.rounded(.up)), noQueue ? Int(life.rounded(.up)) : nil)
}

/// Queue one line for one session and stay for the grace, shared by both verbs in this namespace.
///
/// `requestIntent` is the only difference between them on this path, and it travels on the request
/// rather than changing anything here: what it authorises happens at the far end, at the instant the
/// line lands (`sessionClearMovesAccounts`).
///
/// `requiredProvider` is what `tally send <claude|codex>` named, and nil from every other caller:
/// the two verbs in the `session` namespace have nothing to compare a provider against, and a
/// check with nothing to check is a filter that does nothing.
func queueSessionLine(_ intent: SessionSendIntent, requestIntent: String?,
                      requiredProvider: String? = nil, model: String? = nil,
                      effort: String? = nil, waitFor: TimeInterval? = nil, deadlineMs: Int64? = nil,
                      trace: SessionLineTrace? = nil) -> Int32 {
    if let problem = sessionSendProblem(intent) { return refuseLine(trace, .usage, problem) }
    // The marker this process carries, checked for liveness: the session it descends from. Trusted
    // rather than corroborated, the rule SessionAddressing.swift states - a command typed (or run as
    // a tool call) inside a session descends from it, which is the case corroboration exists to tell
    // apart from a prompt somebody was merely told about.
    let marker = SessionMarkerTrust.trusted(liveSessionMarker())
    // THE ADDRESSING BOTH VERBS SHARE, and the refusals with it (SessionAddressing.swift): what is
    // left here is the one thing that really does differ between them, which is what a session that
    // cannot accept direct input should be told.
    let sessionKey: String
    switch addressedSessionKey(intent, marker: marker) {
    case .session(let key):
        sessionKey = key
    case .monitoringOnly(let key):
        if let refusal = sessionSendRefusalDetail(pid: key, dir: supervisorStateDir) { return refuseLine(trace, refusal) }
        return refuseLine(trace, .unsupportedTransport, "This Codex session cannot accept direct input. Nothing was queued.")
    case .asleep(let why):
        return refuseLine(trace, .asleep, why)
    case .refused(let why):
        return refuseLine(trace, .targetUnavailable, why)
    }
    trace?.sessionKey = sessionKey
    // A LONG `--wait` FROM THE SESSION BEING CHANGED, ahead of every sweep and write below
    // (SessionModelReport.swift says why it is refused rather than shortened).
    if sessionModelSelfWaitRefused(wait: waitFor, ownSession: marker.adopted(sessionKey) != nil) {
        return refuseLine(trace, .usage, sessionModelSelfWaitRefusal(sessionKey: sessionKey),
                          exitCode: sessionModelSelfWaitExitCode)
    }
    // WHICH KIND OF SESSION THIS TURNED OUT TO BE. Asked HERE and nowhere earlier, because here is
    // where all three ways of naming one have become the same key: a pid, a directory and this
    // session are checked by one line rather than by three that could disagree. Asked before
    // anything is written, so a refusal is a send that never happened. The directory route has
    // already been filtered by provider on its way through the roster
    // (SessionProjectAddress.swift), and this asks the same question of the session it arrived at.
    if let requiredProvider,
       let mismatch = sessionProviderMismatch(
           wanted: requiredProvider,
           found: sessionProviderName(sessionKey: sessionKey, dir: supervisorStateDir),
           sessionKey: sessionKey) {
        return refuseLine(trace, .providerMismatch, mismatch)
    }
    // Whether anything will read the request, through the same answer `tally account` and `tally
    // model` get. Judged only where the session named ITSELF (`adopted` returns nil when the
    // directory answered, or when --session named somebody else): the version stamped in this
    // environment describes this session's supervisor and says nothing about another one's.
    // A clear rides the send's capability check: a Codex supervisor answers it by reopening the
    // window as the project's default provider, or refuses it unread (B-1706, ProviderReopen.swift).
    // A first prompt was admitted where the window was chosen (`runSessionSend`): the window has no conversation to ask.
    if !intent.firstPrompt {
        let state = readSessionState(pid: sessionKey)
        if let refusal = sendLineAdmission(pid: sessionKey, dir: supervisorStateDir.path, text: intent.text,
                                           isClear: requestIntent == sessionClearIntent,
                                           clears: sessionCodexClearsProbe {
                                               codexClearReopens(directory: state?.directory,
                                                                 supervisorVersion: state?.supervisorVersion)
                                           }) {
            return refuseLine(trace, refusal)
        }
    }
    let honourability = liveRequestHonourability(marker: marker.adopted(sessionKey))
    if let tooOld = sendHonourabilityRefusal(honourability: honourability.ffi) {
        return refuseLine(trace, tooOld)
    }
    // A window outside tmux is its own refusal (exit 7), ahead of every write below.
    if requestIntent == sessionModelRequestIntent,
       let noTmux = sessionModelNoTmuxRefusal(sessionKey: sessionKey) {
        return refuseLine(trace, .unsupportedTransport, noTmux, exitCode: sessionModelNoTmuxExitCode)
    }
    // A COMPOSER-ONLY LINE NEEDS A SUPERVISOR THAT READS THE FLAG. One that predates it ignores the
    // unknown key and serves the line as a plain send, which types it into whatever dialog is open:
    // the one thing this flag exists to rule out. So that skew is a refusal, not a note
    // (`sessionInputSkewNote` covers the case where the request means the same to both builds).
    // Read off the session's own state file rather than this environment, so it holds for a
    // session named by `--session` or `--project` as well as for this one.
    // A model pick is always composer-only, and is Claude-only and needs a supervisor that can
    // drive the menu on top of that (SessionModelCommand.swift), so it shares this refusal.
    if intent.composerOnly,
       let unsupported = sessionInputComposerOnlyUnsupported(
           supervisorVersion: readSessionState(pid: sessionKey)?.supervisorVersion)
           ?? (requestIntent == sessionModelRequestIntent
               ? sessionModelQueueRefusal(sessionKey: sessionKey) : nil) {
        return refuseLine(trace, .unsupportedTransport, unsupported)
    }
    // A clear due to reopen as another provider needs a supervisor that does (B-1706).
    if requestIntent == sessionClearIntent, let old = sessionClearReopenRefusal(sessionKey: sessionKey) {
        return refuseLine(trace, .unsupportedTransport, old)
    }
    // Both husk sweeps, at the only moment this directory grows. The requests are swept by the same
    // loop every per-session channel uses; the answers need their own, because that loop reads a
    // file name as a pid outright (SessionInputRequest.swift).
    sweepDeadSessionRequests(dir: sessionInputDir)
    sweepDeadSessionInputResults(dir: sessionInputDir)
    // ONE SEND AT A TIME AT ONE ADDRESS: refused rather than written over whatever is still there, where
    // "still there" spans both slots, the writing marker and the shared answer. The question, the removal
    // of an answer nobody can still collect (a husk) and the publish below are ONE step under the
    // directory lock in the Rust crate (`enqueue_vacant`): asked here and published later, two senders
    // that both read an empty address would both be told "queued" and the second would erase the first.
    // After the sweeps, so a husk left by a session that has since died is not mistaken for an occupant.
    // IS THIS OUR OWN SESSION? The marker answers it, and only where the resolution actually USED
    // it: `adopted` is nil when the directory found the session or when `--session` named somebody
    // else, and both of those are callers standing outside the turn they are writing into. It no
    // longer decides how long to wait (nobody waits long any more, `sessionInputGraceSeconds` says
    // why); what is left to it is the one question that really does differ - whether the supervisor
    // being waited on is this process's own ancestor, and so alive by construction.
    let ownSession = marker.adopted(sessionKey) != nil
    // ASKED BEFORE THE REQUEST IS WRITTEN, because the request carries the answer: how long this
    // caller will be there decides how long its receipt is anybody's to collect
    // (`SessionInputRequest.waitSeconds`).
    // `--no-queue` stays past the line's life by `sessionInputNoQueueGrace`, so the supervisor's
    // refusal (or a receipt for a line typed at the last moment) is read rather than guessed at.
    let seconds = sessionInputRequestSeconds(waitFor: waitFor, noQueue: intent.noQueue)
    let wait = seconds.wait
    let request = SessionInputRequest(epoch: Int(Date().timeIntervalSince1970 * 1000),
                                      text: intent.text, waitSeconds: seconds.waitSeconds,
                                      intent: requestIntent,
                                      life: seconds.lifeSeconds,
                                      composerOnly: intent.composerOnly ? true : nil,
                                      model: model, effort: effort, pin: intent.pin,
                                      waitTurn: intent.awaitsTurn ? true : nil, deadlineMs: deadlineMs)
    do {
        if let refused = try queuePinnedRequest(request, sessionKey: sessionKey, trace: trace, firstPrompt: intent.firstPrompt) { return refused }
    } catch {
        return refuseLine(trace, .targetUnavailable, "cannot write \(sessionInputFile(sessionKey: sessionKey).path): "
            + "\(error.localizedDescription)", exitCode: 1)
    }
    // WHICH BUILD IS ABOUT TO READ IT, said only once something was actually queued: a version
    // skew changes what this line is served on, and the caller is told `queued` either way
    // (`sessionInputSkewNote` carries the whole argument).
    if let skew = sessionInputSkewNote(honourability) { warn(skew) }
    let answer = awaitSessionInputResult(
        sessionKey: sessionKey, epoch: request.epoch, timeout: wait,
        // Not asked of our own session: this process descends from that supervisor, so it is alive
        // by construction, and the one thing this wait can never be is abandoned for its absence.
        abandon: { ownSession ? nil : sessionInputAbandonment(sessionKey: sessionKey) },
        // A pinned line is answered under its own request id (Rust `store::answer_names`).
        read: request.pin == nil ? { readSessionInputResult(sessionKey: $0) }
            : { readSessionInputExactResult(sessionKey: $0, request: request) })
    let result: SessionInputResult
    switch answer {
    case .answered(let answered):
        result = answered
    case .abandoned(let why):
        return reportLineEnding(.unanswered(.supervisorExited(why)), sessionKey: sessionKey, trace: trace)
    case .timedOut where intent.noQueue:
        // NOT QUEUED, BY REQUEST. Withdrawn here as well as refused there, because a supervisor
        // from before `life` existed would still hold the line for the full quarter hour.
        if sessionInputWithdraw(sessionKey: sessionKey, request: request) {
            return reportLineEnding(.withdrawn(waited: wait), sessionKey: sessionKey, trace: trace)
        }
        // Gone from disk with no answer read: the supervisor took it and has not said what became
        // of it, so this is unconfirmed rather than withdrawn.
        return reportLineEnding(.unanswered(.takenWithoutAnswer(waited: Int(wait))), sessionKey: sessionKey, trace: trace)
    case .timedOut:
        // THE ORDINARY ENDING RATHER THAN A FAILURE, and the one thing that changed here on
        // 2026-08-18. The line is queued, the session's own turn is what it is waiting for, and
        // leaving is how it gets typed rather than how it is lost - for a caller inside that
        // session because staying holds the turn open, and for one outside it because a request may
        // legitimately sit queued for a quarter of an hour and "nobody answered" would be a lie
        // about a line that is very much alive.
        let queued = sessionInputQueuedMessage(sessionKey: sessionKey, doing: readSessionState(pid: sessionKey)?.state,
                                               mayMove: requestIntent == sessionClearIntent,
                                               reopens: requestIntent == sessionClearIntent
                                                   && sessionProviderName(sessionKey: sessionKey, dir: supervisorStateDir) == "codex")
        trace?.end = .leftQueued
        trace?.said = queued
        lineSay(queued, trace: trace)
        return 0
    }
    // Read, so it stops being an answer waiting for somebody.
    clearSessionInputAnswer(sessionKey: sessionKey, request: request)
    // The one line answering the command goes to stdout when the text landed, so a script can read
    // it; everything else is stderr, like every other failure here.
    return reportLineEnding(.answered(result), sessionKey: sessionKey, trace: trace)
}

// `sessionSendUsage`, the text of `tally session send --help`, is in SessionSendUsage.swift.

/// `tally session window-status` (SessionWindowStatus.swift), here so every suite that compiles
/// `sessionUsage` has it.
let sessionWindowStatusUsage = """
usage: tally session window-status --version 1 --sid <thread-uuid> --cwd <dir> [--window-id <uuid> | --capture]

Prints one JSON object (version 1) saying whether the supervised Codex window a conversation was
opened in is still there: state `online`, `unknown` or `confirmed_closed`, with a reason. --capture,
run from inside that window, also returns the window's id to store for later queries. Read-only.

Exit codes: 0 an answer was printed (any state); 2 invalid arguments or unsupported version;
1 the answer could not be written.
"""

/// What a missing or unknown verb is told: the first line of each verb's own text rather than a
/// third copy of them, so what the namespace says cannot drift from what its verbs document.
let sessionUsage = [sessionListUsage, sessionSendUsage, sessionClearUsage, sessionModelUsage, sessionSkipUpdateUsage, sessionSelfUpdateUsage,
                    sessionWindowStatusUsage]
    .map { String($0.prefix { $0 != "\n" }) }
    .joined(separator: "\n       ")

/// `tally session <verb>`: the acts a supervised session can be asked to perform on itself.
func runSession(args: [String]) -> Int32 {
    switch args.first {
    case "list": return runSessionList(args: Array(args.dropFirst()))
    case "machine": return runSessionMachine(args: Array(args.dropFirst()))
    case "send":
        return runSessionSend(args: Array(args.dropFirst()))
    case "clear":
        return runSessionClear(args: Array(args.dropFirst()))
    case "model": return runSessionModel(args: Array(args.dropFirst()))
    case "skip-update": return runSessionSkipUpdate(args: Array(args.dropFirst()))
    case "self-update": return runSessionSelfUpdate(args: Array(args.dropFirst()))
    default:
        // Named rather than defaulted, the rule `runCompletion` states: a bare `tally session` is a
        // usage error rather than a guess, so the day a second verb arrives nothing that was written
        // down changes meaning.
        warn(sessionUsage)
        return 2
    }
}
