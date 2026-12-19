//! UniFFI surface of how one line ended (rust/crates/session-send/src/line_end.rs): every exit of a
//! send hands over its ending as a value, and the `--json` document, `written`, state and kind are
//! Rust's reading of it. Swift words the sentence and returns the exit code; it decides none of these.
use crate::uniffi_sessionsend::{target, FfiSendCompletion, FfiSendError, FfiSendTarget, FfiWritten};
use tally_session_send::line_end::{self, LineEnd, LineIn};

#[derive(uniffi::Enum, Clone)]
pub enum FfiLineEnd {
    Refused { kind: FfiSendError, message: String },
    Withdrawn { message: String },
    Answered { outcome: String, written: Option<String>, may_have_written: Option<bool>, ok: bool, message: String },
    SupervisorExited { message: String },
    TakenWithoutAnswer { message: String },
    LeftQueued,
    Wrote { state: String, written: FfiWritten },
    WroteThenFailed { state: String, written: FfiWritten, kind: FfiSendError, message: String },
    Unrecorded { exit_code: i32 },
}

impl From<FfiLineEnd> for LineEnd {
    fn from(e: FfiLineEnd) -> Self {
        match e {
            FfiLineEnd::Refused { kind, message } => LineEnd::Refused { kind: kind.into(), message },
            FfiLineEnd::Withdrawn { message } => LineEnd::Withdrawn { message },
            FfiLineEnd::Answered { outcome, written, may_have_written, ok, message } => LineEnd::Answered { outcome, written, may_have_written, ok, message },
            FfiLineEnd::SupervisorExited { message } => LineEnd::SupervisorExited { message },
            FfiLineEnd::TakenWithoutAnswer { message } => LineEnd::TakenWithoutAnswer { message },
            FfiLineEnd::LeftQueued => LineEnd::LeftQueued,
            FfiLineEnd::Wrote { state, written } => LineEnd::Wrote { state, written: written.into() },
            FfiLineEnd::WroteThenFailed { state, written, kind, message } => LineEnd::WroteThenFailed { state, written: written.into(), kind: kind.into(), message },
            FfiLineEnd::Unrecorded { exit_code } => LineEnd::Unrecorded { exit_code },
        }
    }
}

/// What the ending left in the window, for the sentence a caller reads and for `--json`.
#[uniffi::export]
pub fn send_line_end_written(end: FfiLineEnd) -> FfiWritten {
    LineEnd::from(end).written().into()
}

/// The exit code a waiting send ends with when its line was refused before anything was written.
#[uniffi::export]
pub fn send_line_end_refusal_exit_code(end: FfiLineEnd) -> Option<i32> {
    LineEnd::from(end).refusal_exit_code()
}

/// The `--json` document of a send that did not wait, under the id the request was pinned with (if any).
#[uniffi::export]
pub fn send_line_end_json(
    end: FfiLineEnd,
    target_row: Option<FfiSendTarget>,
    transport_kind: String,
    provider: String,
    native_prompt_seen: bool,
    request_id: Option<String>,
) -> String {
    LineEnd::from(end).document(target(target_row), &transport_kind, &provider, native_prompt_seen).with_request_id(request_id).to_json()
}

/// The `--json` document of a send that waited.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn send_line_end_waited_json(
    end: FfiLineEnd,
    request_id: Option<String>,
    target_row: Option<FfiSendTarget>,
    transport_kind: String,
    provider: String,
    native_prompt_seen: bool,
    completion: std::sync::Arc<FfiSendCompletion>,
) -> String {
    LineEnd::from(end)
        .waited_document(target(target_row), &transport_kind, &provider, native_prompt_seen, completion.0.clone())
        .with_request_id(request_id)
        .to_json()
}

impl From<LineEnd> for FfiLineEnd {
    fn from(e: LineEnd) -> Self {
        match e {
            LineEnd::Refused { kind, message } => FfiLineEnd::Refused { kind: kind.into(), message },
            LineEnd::Withdrawn { message } => FfiLineEnd::Withdrawn { message },
            LineEnd::Answered { outcome, written, may_have_written, ok, message } => FfiLineEnd::Answered { outcome, written, may_have_written, ok, message },
            LineEnd::SupervisorExited { message } => FfiLineEnd::SupervisorExited { message },
            LineEnd::TakenWithoutAnswer { message } => FfiLineEnd::TakenWithoutAnswer { message },
            LineEnd::LeftQueued => FfiLineEnd::LeftQueued,
            LineEnd::Wrote { state, written } => FfiLineEnd::Wrote { state, written: written.into() },
            LineEnd::WroteThenFailed { state, written, kind, message } => FfiLineEnd::WroteThenFailed { state, written: written.into(), kind: kind.into(), message },
            LineEnd::Unrecorded { exit_code } => FfiLineEnd::Unrecorded { exit_code },
        }
    }
}

/// How a queued line ended, as the CLI read it (`line_end::LineIn`).
#[derive(uniffi::Enum)]
pub enum FfiLineIn {
    Answered { outcome: String, detail: Option<String>, written: Option<String>, may_have_written: Option<bool> },
    SupervisorExited { why: String },
    TakenWithoutAnswer { waited: u32 },
    Withdrawn { message: String },
}

/// The sentence, its stream, the exit code, what the line left and the ending the document is made from.
#[derive(uniffi::Record)]
pub struct FfiLineVerdict {
    pub sentence: String,
    pub to_stdout: bool,
    pub exit_code: i32,
    pub written: FfiWritten,
    pub end: FfiLineEnd,
}

/// Say how one queued line ended (`line_end::project_line_end`); Swift prints the sentence and exits.
#[uniffi::export]
pub fn send_project_line_end(input: FfiLineIn, session_key: String) -> FfiLineVerdict {
    let input = match input {
        FfiLineIn::Answered { outcome, detail, written, may_have_written } => LineIn::Answered { outcome, detail, written, may_have_written },
        FfiLineIn::SupervisorExited { why } => LineIn::SupervisorExited { why },
        FfiLineIn::TakenWithoutAnswer { waited } => LineIn::TakenWithoutAnswer { waited },
        FfiLineIn::Withdrawn { message } => LineIn::Withdrawn { message },
    };
    let v = line_end::project_line_end(input, &session_key);
    FfiLineVerdict { sentence: v.sentence, to_stdout: v.to_stdout, exit_code: v.exit_code, written: v.written.into(), end: v.end.into() }
}

/// Whether a supervisor's outcome word means what the caller asked for happened; a word nobody knows is not.
#[uniffi::export]
pub fn send_delivery_outcome(outcome: String) -> bool {
    line_end::delivery_outcome(&outcome)
}

/// The exit code of one answered line.
#[uniffi::export]
pub fn send_answered_exit_code(outcome: String) -> i32 {
    line_end::answered_exit_code(&outcome)
}

/// How `session model` and `session clear` end a refusal of the window they named.
#[uniffi::export]
pub fn send_named_window_refusal_exit(kind: FfiSendError) -> i32 {
    line_end::named_window_refusal_exit(kind.into())
}

/// Whether the document says the provider's native prompt was read back (the answer was `submitted`).
#[uniffi::export]
pub fn send_native_prompt_seen(outcome: Option<String>) -> bool {
    line_end::native_prompt_seen(outcome.as_deref())
}
