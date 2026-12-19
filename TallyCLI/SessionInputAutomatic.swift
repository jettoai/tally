import Foundation

// THE WRITERS NOBODY ASKED FOR: the gate they pass on top of the shared table, and the reading an
// input log line records beside whatever any writer typed.
//
// Split from SessionInput.swift on size. That file keeps the table every writer shares; this one
// holds the row only the automatic writers ask (the quota knock, the host-health knock, the cap
// resume and the limit reset), so a requested line can never be handed it by accident. The names of
// every hold, and what a refusal says about each, are here too.

/// What is standing between a pending request and the terminal, in the shapes a caller can act
/// on differently.
///
/// NAMED RATHER THAN COUNTED, and that is the point of the type. The wait used to report "still
/// working after 120s" whatever had actually held it, so a caller whose line was blocked by
/// somebody typing, by a restart, or by its own unfinished turn was told the same sentence about
/// all three - and the one it most often was (its own turn) is the one it could have done something
/// about. Every refusal below is built from this, so the wait and the sentence cannot drift.
enum SessionInputHold: Codable, Equatable {
    /// The conversation itself is mid-turn: its transcript is moving, or a tool call it opened has
    /// not come back. Subagents writing in the background are NOT this (see `sessionInputHold`).
    case turn
    /// It has not said what it is doing at all, which is the one hold that never lifts by waiting.
    case notReporting
    /// Somebody is typing in that terminal, and injected bytes would interleave with their line.
    case keyboard
    /// This tick is about to replace the child, so anything typed now goes to a process that is
    /// being terminated.
    case restart
    /// A dialog may be standing in front of that composer. Only the writers nobody asked for are
    /// held on it (`automaticSessionInputHold`); a requested line is never handed this reading.
    case dialog
    /// The screen shows a menu in front of that composer or cannot say there is none, or the registry
    /// names one, and the line is no answer to it (SessionScreenMenu.swift). A requested line waits
    /// it out.
    case menu

    /// What a refusal says about this hold, worded for the person reading stderr rather than for
    /// the log. `ttl` is named in every one of them: the sentence has to say what ran out as well
    /// as what stood.
    ///
    /// EVERY SENTENCE IS ABOUT THE INSTANT THE CLOCK RAN OUT, and none of them claims anything
    /// about the two minutes before it. A hold is sampled once, on the tick that finds the request
    /// expired, and the gates change from tick to tick: a line held by somebody typing for 119
    /// seconds and by an open turn for the last one was described as having been in a turn "for the
    /// whole 120s", which is a duration this decision never measured (codex review of 0c9798b). The
    /// two sentences that said so are now worded like the two that always were right. Recording the
    /// history instead was weighed and refused: it would mean writing a reason per tick to a file
    /// the caller does not read, for a sentence whose job is to tell that caller what to do NEXT.
    func sentence(ttl: TimeInterval) -> String {
        let seconds = Int(ttl)
        switch self {
        case .turn:
            return "it was still inside a turn of its own when its \(seconds)s ran out"
        case .notReporting:
            return "it was still reporting nothing about itself when its \(seconds)s ran out"
        case .keyboard:
            return "somebody was typing in that terminal when the \(seconds)s ran out"
        case .restart:
            return "this session was being restarted when the \(seconds)s ran out"
        case .dialog:
            return "a dialog was open in that session when its \(seconds)s ran out"
        case .menu:
            return "a menu was open in front of the composer, or its screen could not be read "
                + "(grep input=screen- in input.log), when its \(seconds)s ran out"
        }
    }
}

/// The gate every writer NOBODY ASKED FOR passes before it types: the shared table, then one row
/// of its own.
///
/// A LINE NOBODY ASKED FOR IS NEVER AN ANSWER. With a permission request, a plan approval or a
/// structured question on top of the composer, the first bytes typed close it or pick an option and
/// the rest become a prompt (issue #2: a host-health alert selected option 1 of an open question).
/// `sessionInputHold` lets `blocked` and `idle` through on purpose, because the requested line
/// exists partly to answer those dialogs, so the extra row lives here.
///
/// `dialogPossible` IS `SessionTick.dialogPossible`, NEVER `state == .blocked`: a soft
/// `idle_prompt` folds into `blocked` for every quiet session on a machine with the notification
/// hook installed, and holding on it would stop every automatic line there. It fails toward a hold:
/// an unknown notification type is hard, and a registry that cannot be read counts as a dialog.
///
/// THE SHARED TABLE COMES FIRST so its stated precedence is not reordered here; this row only
/// decides which word a hold carries when both apply.
func automaticSessionInputHold(state: SupervisedState, quiet: SessionQuiet, turnEnded: Bool,
                               keyboardIdle: Bool, relaunchPlanned: Bool,
                               dialogPossible: @autoclosure () -> Bool) -> SessionInputHold? {
    if let hold = sessionInputHold(state: state, quiet: quiet, turnEnded: turnEnded,
                                   keyboardIdle: keyboardIdle, relaunchPlanned: relaunchPlanned) {
        return hold
    }
    return dialogPossible() ? .dialog : nil
}

/// What an input log line records beside a line that went to a composer: the board's word, which
/// kind of wait stood behind it, and what Claude Code's registry said about a dialog. Three state
/// words, no text and nothing secret.
struct SessionInputSeen: Equatable {
    var state: SupervisedState
    var wait: UserWait?
    var registry: Bool?

    var fields: String {
        let waitWord: String
        switch wait {
        case .hard?: waitWord = "hard"
        case .soft?: waitWord = "soft"
        case nil: waitWord = "none"
        }
        let registryWord = registry.map { $0 ? "waiting" : "clear" } ?? "unread"
        return "state=\(state.rawValue) wait=\(waitWord) registry=\(registryWord)"
    }
}
