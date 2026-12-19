//! How one line ended, said where it ended, and the ONE projection of that onto the `--json` document.
//!
//! Every exit of a send hands the document its ending as a value: the CLI no longer captures what a
//! run printed and guesses a state, a `written` and a kind back from sentences and exit codes. The
//! three that can be told apart only here are decided here: `state`, `written` (never `nothing` for an
//! ending that did not say so), the `error.kind` and the receipt. An exit that never recorded how it
//! ended is `Unrecorded`, which reads as `unknown`: only an ending that CONFIRMS nothing was published
//! (`Refused`, `Withdrawn`) can read as `nothing`.

use crate::permit::WriteState;
use crate::result::{after_write, looked, receipt, refused, sent, waited, Completion, Document, ErrorInfo, ErrorKind, Written};
use crate::result::TargetInfo;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LineEnd {
    /// Refused before anything was published.
    Refused { kind: ErrorKind, message: String },
    /// The caller took the line back before it was written.
    Withdrawn { message: String },
    /// The supervisor answered: its outcome word as it wrote it, its `written`, the legacy flag, and
    /// whether the command exits 0.
    Answered { outcome: String, written: Option<String>, may_have_written: Option<bool>, ok: bool, message: String },
    /// No answer came because the supervisor exited: it may have typed the line first.
    SupervisorExited { message: String },
    /// The supervisor took the line and never answered.
    TakenWithoutAnswer { message: String },
    /// Queued, and the caller left (exit 0).
    LeftQueued,
    /// A transport that reports itself (the native write): the state it reached and what it left.
    Wrote { state: String, written: Written },
    /// The same, ended with a refusal after the attempt.
    WroteThenFailed { state: String, written: Written, kind: ErrorKind, message: String },
    /// The run ended without saying how.
    Unrecorded { exit_code: i32 },
}

/// The kind a supervisor answer that did not land is reported as.
fn answered_kind(outcome: &str) -> ErrorKind {
    match outcome {
        "refused-dialog" => ErrorKind::DialogOpen,
        "stale-target" => ErrorKind::StaleTarget,
        "refused-model-no-tmux" => ErrorKind::UnsupportedTransport,
        _ => ErrorKind::TargetUnavailable,
    }
}

fn error(kind: ErrorKind, message: &str) -> Option<ErrorInfo> {
    Some(ErrorInfo { kind: kind.as_str(), message: message.to_string(), candidates: vec![] })
}

impl LineEnd {
    pub fn written(&self) -> Written {
        match self {
            LineEnd::Refused { .. } | LineEnd::Withdrawn { .. } => Written::Known(WriteState::Nothing),
            LineEnd::Answered { outcome, written, may_have_written, .. } => Written::from_supervisor(outcome, written.as_deref(), *may_have_written),
            LineEnd::Wrote { written, .. } | LineEnd::WroteThenFailed { written, .. } => *written,
            _ => Written::Unknown,
        }
    }

    /// The transport state the document carries for an ending.
    pub fn state(&self) -> String {
        match self {
            LineEnd::Refused { .. } => "not_sent".into(),
            LineEnd::Withdrawn { .. } => "withdrawn".into(),
            LineEnd::Answered { outcome, .. } => outcome.clone(),
            LineEnd::LeftQueued => "queued".into(),
            LineEnd::Wrote { state, .. } | LineEnd::WroteThenFailed { state, .. } => state.clone(),
            _ => "unconfirmed".into(),
        }
    }

    /// The exit code a waiting send ends with when its line was refused before anything was written: its
    /// kind's own, whatever code the queueing returned. None for any other ending.
    pub fn refusal_exit_code(&self) -> Option<i32> {
        if self.written() != Written::Known(WriteState::Nothing) {
            return None;
        }
        match self {
            LineEnd::Refused { kind, .. } | LineEnd::WroteThenFailed { kind, .. } => Some(kind.exit_code()),
            LineEnd::Answered { ok: false, outcome, .. } => Some(answered_kind(outcome).exit_code()),
            _ => None,
        }
    }

    /// The line's time ran out: the caller took it back, or the supervisor refused it as expired.
    pub fn expired(&self) -> bool {
        matches!(self, LineEnd::Withdrawn { .. })
            || matches!(self, LineEnd::Answered { outcome, .. } if outcome == "refused-expired" || outcome == "refused-not-reporting")
    }

    pub fn document(&self, target: Option<TargetInfo>, transport_kind: &str, provider: &str, native_prompt_seen: bool) -> Document {
        let receipt = receipt(provider, native_prompt_seen);
        let (state, written) = (self.state(), self.written());
        let landed = matches!(written, Written::Known(WriteState::Whole | WriteState::Partial));
        match self {
            LineEnd::Refused { kind, message } => refused(*kind, message.clone(), transport_kind, vec![], target),
            LineEnd::Withdrawn { message } => refused(ErrorKind::TargetBusy, message.clone(), transport_kind, vec![], target),
            LineEnd::Wrote { .. } if written == Written::Known(WriteState::Nothing) => looked(target, transport_kind, &state),
            LineEnd::Answered { ok: true, .. } | LineEnd::Wrote { .. } if landed => after_write(target, transport_kind, &state, written, receipt, None),
            LineEnd::Answered { ok: true, .. } | LineEnd::Wrote { .. } | LineEnd::LeftQueued => sent(target, transport_kind, &state, receipt),
            LineEnd::Answered { outcome, message, .. } => after_write(target, transport_kind, &state, written, receipt, error(answered_kind(outcome), message)),
            LineEnd::SupervisorExited { message } => after_write(target, transport_kind, &state, written, receipt, error(ErrorKind::StaleTarget, message)),
            LineEnd::TakenWithoutAnswer { message } => after_write(target, transport_kind, &state, written, receipt, error(ErrorKind::TargetUnavailable, message)),
            LineEnd::WroteThenFailed { kind, message, .. } if written == Written::Known(WriteState::Nothing) => {
                refused(*kind, message.clone(), transport_kind, vec![], target)
            }
            LineEnd::WroteThenFailed { kind, message, .. } => after_write(target, transport_kind, &state, written, receipt, error(*kind, message)),
            LineEnd::Unrecorded { exit_code } => {
                let why = format!("the send ended with exit code {exit_code} without saying how, so what it left in the window is unknown");
                after_write(target, transport_kind, &state, written, receipt, error(ErrorKind::TargetUnavailable, &why))
            }
        }
    }

    /// The document of a send that waited. A line whose time ran out reads `withdrawn`, whoever noticed first.
    pub fn waited_document(&self, target: Option<TargetInfo>, transport_kind: &str, provider: &str, native_prompt_seen: bool, completion: Completion) -> Document {
        let state = if self.expired() { "withdrawn".to_string() } else { self.state() };
        waited(target, transport_kind, &state, self.written(), receipt(provider, native_prompt_seen), completion)
    }
}

// MARK: - The projection of one queued line's ending

/// Outcomes that mean what the caller asked for happened (a line sent, a window closed by moving or reopening it, a model set).
pub fn delivery_outcome(outcome: &str) -> bool {
    matches!(outcome, "submitted" | "first-sent" | "moved-account" | "reopened-provider" | "model-set")
}

/// The exit code of one answered line: 6 kept out of a dialog, 1 the menu saved a default, 7 outside tmux, 4 stale, 0 delivered, else 3.
/// A word this build does not know is a refusal (3), never a delivery.
pub fn answered_exit_code(outcome: &str) -> i32 {
    match outcome {
        "refused-dialog" => 6,
        "model-saved-default" => 1,
        "refused-model-no-tmux" => 7,
        "stale-target" => 4,
        o if delivery_outcome(o) => 0,
        _ => 3,
    }
}

/// How `session model` and `session clear` end a window refusal: 3, except the two answers the resolver adds.
pub fn named_window_refusal_exit(kind: ErrorKind) -> i32 {
    match kind {
        ErrorKind::StaleTarget | ErrorKind::UnsupportedTransport => kind.exit_code(),
        _ => 3,
    }
}

/// Only an answer of `submitted` saw the provider's native prompt.
pub fn native_prompt_seen(outcome: Option<&str>) -> bool {
    outcome == Some("submitted")
}

/// How a queued line ended, as the CLI read it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LineIn {
    Answered { outcome: String, detail: Option<String>, written: Option<String>, may_have_written: Option<bool> },
    SupervisorExited { why: String },
    TakenWithoutAnswer { waited: u32 },
    Withdrawn { message: String },
}

/// What a caller is told, where it is told, what it exits on, and the ending the document is made from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LineVerdict {
    pub sentence: String,
    pub to_stdout: bool,
    pub exit_code: i32,
    pub written: Written,
    pub end: LineEnd,
}

/// The wording of one answer. A word this build does not know is reported verbatim: a CLI one version behind
/// a supervisor has nothing else to go on. `detail` is appended to every wording, the successes included.
fn answer_sentence(outcome: &str, detail: Option<&str>, key: &str) -> String {
    let d = detail.map(|d| format!(" ({d})")).unwrap_or_default();
    match outcome {
        "submitted" => format!("sent to session {key}{d}"),
        // The first prompt of a window with no conversation yet: whole and given its Return, with no native prompt to read back.
        "first-sent" => "Sent. Waiting for the first turn.".to_string(),
        "first-pasted" => "Pasted but not sent.".to_string(),
        "unconfirmed-input" => format!("unconfirmed: inspect session {key} before retrying{d}"),
        "refused-unsafe-input" => format!("refused: cannot verify the Codex composer is empty{d}"),
        "refused-too-long" => format!("refused: too long{d}"),
        "refused-not-reporting" => format!("refused: session {key} never reported what it was doing, so nothing was typed into it{d}"),
        "refused-expired" => format!("refused: session {key} never reached a moment this could be typed at{d}"),
        "failed-tty" => format!("failed: the session's terminal refused the write{d}"),
        "refused-dialog" => format!("refused: a dialog may be standing in front of session {key}'s composer, so nothing was typed{d}"),
        // A delivery worded as what happened: nothing was typed into the session.
        "moved-account" => format!("window closed by moving session {key}{d}"),
        "reopened-provider" => format!("window closed by reopening session {key}{d}"),
        "refused-reopen-held" => format!("refused: session {key} was left as it was{d}"),
        "model-set" => format!("model set for session {key} only{d}"),
        "refused-model-missing" => format!("refused: the /model menu of session {key} has no such entry; nothing was changed{d}"),
        "refused-model-screen" => format!("refused: could not read or drive the /model menu of session {key}{d}"),
        "refused-model-no-tmux" => format!("refused: session {key} runs outside tmux, so its /model menu cannot be read or driven; nothing was typed{d}"),
        "model-saved-default" => format!("failed: the /model menu saved the pick as the default for new sessions; check settings.json{d}"),
        "stale-target" => format!("stale: the window at session {key} is not the one this line was addressed to, so nothing was typed and it was not sent anywhere else{d}"),
        _ => format!("the supervisor answered \"{outcome}\"{d}"),
    }
}

/// What is added to the sentence of a line that did not land but may have been typed.
fn left_behind(outcome: &str, written: Written, key: &str) -> String {
    if delivery_outcome(outcome) || matches!(outcome, "unconfirmed-input" | "first-pasted") {
        return String::new();
    }
    match written {
        Written::Known(WriteState::Partial) => {
            let model = matches!(outcome, "refused-model-missing" | "refused-model-screen" | "refused-model-no-tmux" | "model-saved-default");
            let what = if model { "part of /model or a menu key may be left in the composer" } else { "part of the line was typed before the terminal refused the rest" };
            format!("; {what}: inspect session {key} before retrying")
        }
        Written::Unknown => format!("; the line may have been typed: inspect session {key} before retrying"),
        Written::Known(_) => String::new(),
    }
}

/// Say how one queued line ended, once: the sentence, its stream, the exit code, what it left, and the ending for the document.
pub fn project_line_end(input: LineIn, key: &str) -> LineVerdict {
    let said = |sentence: String, exit_code, written, end| LineVerdict { sentence, to_stdout: false, exit_code, written, end };
    match input {
        LineIn::Answered { outcome, detail, written, may_have_written } => {
            let landed = Written::from_supervisor(&outcome, written.as_deref(), may_have_written);
            let sentence = answer_sentence(&outcome, detail.as_deref(), key) + &left_behind(&outcome, landed, key);
            let exit_code = answered_exit_code(&outcome);
            let to_stdout = delivery_outcome(&outcome);
            let end = LineEnd::Answered { outcome, written, may_have_written, ok: exit_code == 0, message: sentence.clone() };
            LineVerdict { sentence, to_stdout, exit_code, written: landed, end }
        }
        LineIn::SupervisorExited { why } => said(why.clone(), 4, Written::Unknown, LineEnd::SupervisorExited { message: why }),
        LineIn::TakenWithoutAnswer { waited } => {
            let s = format!("unconfirmed: the line for session {key} was taken by its supervisor but no answer arrived within {waited}s; read ~/.tally/logs/input.log before retrying");
            said(s.clone(), 3, Written::Unknown, LineEnd::TakenWithoutAnswer { message: s })
        }
        LineIn::Withdrawn { message } => said(message.clone(), 5, Written::Known(WriteState::Nothing), LineEnd::Withdrawn { message }),
    }
}
