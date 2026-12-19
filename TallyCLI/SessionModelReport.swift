import Foundation

// WHAT `tally session model --json` SAYS, and the one refusal `--wait` needs. Split from
// SessionModelCommand.swift so the whole truth table is one pure function a suite can walk row by
// row: nothing here can call `queueSessionLine` without writing into a live conversation.
//
// ONE LINE ON STDOUT, THE REST ON STDERR. The sentences `queueSessionLine` prints are left exactly as
// they are (send and clear are string-locked to them); `runSessionModel` routes their stdout to stderr for
// the length of the call and prints this report to the real stdout afterwards. `trace` is how the
// call's ending reaches this file without touching a line of it (`SessionLineTrace.end` and `.said`:
// every exit records how it ended and in which sentence).
//
// `--wait` FROM INSIDE THE SESSION BEING CHANGED IS REFUSED rather than shortened: the pick only runs
// after the turn that is running this command ends, so waiting longer than the grace holds that turn
// open for nothing (SessionSendWait.swift measured three self-waits killed at 120.2s). Refusing tells
// the caller `--wait` is useless there; capping it silently would look like a window that never changed.

/// Where a sentence a queued line would print on stdout goes while a `--json` run owns stdout.
enum SendStdoutRoute {
    case stdout
    /// `tally session model --json`: every sentence on stderr, the one report line alone on stdout.
    case stderr
    /// The document replaces the sentence.
    case drop
}

/// What `queueSessionLine` learned that its exit code does not carry. Filled in only where the call
/// is made with one; a `send` or a `clear` passes none.
///
/// EVERY EXIT OF A SEND RECORDS HOW IT ENDED HERE (`end`), as a value Rust reads (`send_line_end_json`):
/// the `--json` document is no longer built from captured output and an exit code. An exit that did not
/// record reads `unknown`, never `nothing`.
class SessionLineTrace {
    /// The supervisor's answer, when one arrived inside the wait.
    var answered: SessionInputResult?
    /// How the line ended when no answer was read (the supervisor exited, or took the line and said nothing).
    var unanswered: LineUnanswered?
    /// How the line ended, as the typed ending Rust turns into `state`, `written`, `error.kind` and the receipt.
    var end: FfiLineEnd?
    /// The sentence of that ending, as the caller was told it.
    var said: String?
    var stdout = SendStdoutRoute.stdout
    /// The session the address resolved to.
    var sessionKey: String?

    /// What this ending left in the window; an exit that recorded nothing reads `unknown`.
    func written(exitCode: Int32) -> FfiWritten { sendLineEndWritten(end: end ?? .unrecorded(exitCode: exitCode)) }
}

/// Print one sentence of a send that goes to stdout, where the trace of a `--json` run says it goes.
func lineSay(_ sentence: String, trace: SessionLineTrace?) {
    switch trace?.stdout ?? .stdout {
    case .stdout: print(sentence)
    case .stderr: FileHandle.standardError.write(Data((sentence + "\n").utf8))
    case .drop: break
    }
}

/// Say a refusal where it is decided: its sentence on stderr, the ending into the trace (a refusal that
/// wrote nothing is the only ending that confirms nothing was published; one that left bytes ends
/// `unconfirmed-input` beside its sentence), the exit code back.
@discardableResult
func refuseLine(_ trace: SessionLineTrace?, _ kind: FfiSendError, _ message: String, exitCode: Int32 = 3,
                raw: Bool = false, wrote: FfiWritten = .nothing) -> Int32 {
    if raw { fputs(message + "\n", stderr) } else { warn(message) }
    trace?.end = wrote == .nothing ? .refused(kind: kind, message: message)
        : .wroteThenFailed(state: "unconfirmed-input", written: wrote, kind: kind, message: message)
    trace?.said = message
    return exitCode
}

@discardableResult
func refuseLine(_ trace: SessionLineTrace?, _ refusal: FfiSendRefusal, raw: Bool = false,
                wrote: FfiWritten = .nothing) -> Int32 {
    refuseLine(trace, refusal.kind, refusal.message, exitCode: refusal.exitCode, raw: raw, wrote: wrote)
}

/// What `--wait` from the session's own window exits on. It is the refusal code, said by name so a
/// reader of `queueSessionLine` does not take it for one of the refusals counted in its source.
let sessionModelSelfWaitExitCode: Int32 = 3

/// Whether a `--wait` longer than the grace is being asked from inside the session it would change.
func sessionModelSelfWaitRefused(wait: TimeInterval?, ownSession: Bool) -> Bool {
    ownSession && (wait ?? 0) > sessionInputGraceSeconds
}

func sessionModelSelfWaitRefusal(sessionKey: String) -> String {
    "waiting from inside session \(sessionKey), the session being changed, would hold this turn open, "
        + "and the pick only runs after the turn ends; drop --wait (the pick is queued and done when "
        + "this turn ends). Nothing was queued."
}

/// The one line `--json` prints. `outcome` is one of set, queued, refused, failed, gone; `code` is
/// the exit code of the same run. `supervisorOutcome` is the supervisor's own word, as it wrote it
/// (an unrecognised one included), and appears only when it answered.
struct SessionModelReport: Encodable, Equatable {
    var outcome: String
    var code: Int32
    var session: String?
    var reason: String
    var menuText: String?
    var supervisorOutcome: String?
    /// What the line left in the window: nothing, partial, whole or unknown (`lineVerdict`).
    var written: String
}

/// The report for a run that ended with `code`, or nil for a usage error (nothing to report, and
/// nothing was resolved). `doing` is what the
/// session's supervisor says it is doing, for the sentence of a queued pick.
func sessionModelReport(code: Int32, trace: SessionLineTrace,
                        doing: String? = nil) -> SessionModelReport? {
    guard code != 2 else { return nil }
    func firstLine(_ text: String) -> String {
        String(text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }
    let key = trace.sessionKey
    let written = trace.written(exitCode: code).word
    if let answer = trace.answered {
        let outcome: String
        switch answer.resolved {
        case .modelSet: outcome = "set"
        case .modelSavedDefault, .failedTTY, nil: outcome = "failed"
        default: outcome = "refused"
        }
        var said = answer
        said.detail = answer.detail.map(firstLine)
        return SessionModelReport(
            outcome: outcome, code: code, session: key,
            reason: lineVerdict(.answered(said), sessionKey: key ?? "").sentence, menuText: answer.menuText,
            supervisorOutcome: answer.outcome, written: written)
    }
    if code == 0 {
        return SessionModelReport(
            outcome: "queued", code: code, session: key,
            reason: sessionInputQueuedMessage(sessionKey: key ?? "", doing: doing), written: written)
    }
    let outcome: String
    switch code {
    case 3, sessionInputComposerOnlyExitCode, sessionModelNoTmuxExitCode: outcome = "refused"
    case 4: outcome = "gone"
    default: outcome = "failed"
    }
    return SessionModelReport(outcome: outcome, code: code, session: key,
                              reason: firstLine(trace.said ?? "no reason was given"), written: written)
}

/// The report as the single line `--json` prints: keys sorted, slashes left alone.
func sessionModelReportLine(_ report: SessionModelReport) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) } ?? ""
}
