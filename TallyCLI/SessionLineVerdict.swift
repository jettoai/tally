import Foundation

// HOW ONE QUEUED LINE ENDED, said once. The sentence a caller reads, the exit code, and the `--json`
// `transport.written` all come out of `lineVerdict`, so a plain `type`, a `--wait`, `session model` and
// `session clear` cannot disagree about what a line left in the terminal.
//
// NOT HEARING BACK IS AN ENDING OF ITS OWN. A supervisor that exited, or took the line and never answered,
// may have typed it first (`sessionInputAbandonment` says why), so it is `unknown`, never `nothing`: only
// an answer that says the first byte was never written, or one of the outcomes that are decided before it,
// can read as a send that never left. The JSON side cannot get this wrong by construction: the Rust
// document projection (`LineEnd::document`) refuses to say `not_sent` for any `written` but `nothing`.

/// How a line ended without an answer being read.
enum LineUnanswered: Equatable {
    case supervisorExited(String)
    case takenWithoutAnswer(waited: Int)
}

enum LineEnding {
    case answered(SessionInputResult)
    case unanswered(LineUnanswered)
    /// The caller took the line back before it was written (`--no-queue` or a wait that ran out).
    case withdrawn(waited: TimeInterval)
}

/// The sentence, its stream, the exit code, what the line left and the ending the `--json` document is made
/// from: all of it Rust's reading of how the line ended (`send_project_line_end`).
typealias LineVerdict = FfiLineVerdict

extension FfiWritten {
    var word: String {
        switch self {
        case .nothing: return "nothing"
        case .partial: return "partial"
        case .whole: return "whole"
        case .unknown: return "unknown"
        }
    }
}

func lineVerdict(_ ending: LineEnding, sessionKey: String) -> LineVerdict {
    let input: FfiLineIn
    switch ending {
    case .answered(let result):
        input = .answered(outcome: result.outcome, detail: result.detail, written: result.written,
                          mayHaveWritten: result.writeMayHaveOccurred)
    case .unanswered(.supervisorExited(let why)): input = .supervisorExited(why: why)
    case .unanswered(.takenWithoutAnswer(let waited)): input = .takenWithoutAnswer(waited: UInt32(clamping: waited))
    case .withdrawn(let waited):
        input = .withdrawn(message: sessionInputWithdrawnMessage(sessionKey: sessionKey, waited: waited))
    }
    return sendProjectLineEnd(input: input, sessionKey: sessionKey)
}

/// Say how a queued line ended, once, and return the exit code it ends on. The ending goes into the
/// trace as the value Rust turns into the document.
func reportLineEnding(_ ending: LineEnding, sessionKey: String, trace: SessionLineTrace?) -> Int32 {
    switch ending {
    case .answered(let result): trace?.answered = result
    case .unanswered(let why): trace?.unanswered = why
    case .withdrawn: break
    }
    let verdict = lineVerdict(ending, sessionKey: sessionKey)
    trace?.end = verdict.end
    trace?.said = verdict.sentence
    if verdict.toStdout { lineSay(verdict.sentence, trace: trace) } else { warn(verdict.sentence) }
    return verdict.exitCode
}

