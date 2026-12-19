//! The `--json` document of one send: where it went, what the transport did, whether the other side
//! got it, and whether the turn finished (only when the send waited).
//!
//! THREE QUESTIONS, KEPT APART. `transport` says what this machine did, `receipt` says whether there
//! is positive evidence the window took THIS request, `completion` is `not_requested` unless the send waited
//! (wait.rs). Transport success is never receipt: a socket write or a typed Return is
//! `unconfirmed`, and only evidence tied to the request makes it `received`.

use crate::new_uuid;
use crate::permit::WriteState;
use claude_state::TurnEvidence;
use serde::Serialize;

pub const SCHEMA_VERSION: u32 = 1;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ErrorKind {
    NotFound,
    AmbiguousTarget,
    ProviderMismatch,
    Asleep,
    StaleTarget,
    UnsupportedTransport,
    TargetUnavailable,
    TargetBusy,
    DialogOpen,
    Usage,
}

impl ErrorKind {
    pub fn as_str(self) -> &'static str {
        match self {
            ErrorKind::NotFound => "not_found",
            ErrorKind::AmbiguousTarget => "ambiguous_target",
            ErrorKind::ProviderMismatch => "provider_mismatch",
            ErrorKind::Asleep => "asleep",
            ErrorKind::StaleTarget => "stale_target",
            ErrorKind::UnsupportedTransport => "unsupported_transport",
            ErrorKind::TargetUnavailable => "target_unavailable",
            ErrorKind::TargetBusy => "target_busy",
            ErrorKind::DialogOpen => "dialog_open",
            ErrorKind::Usage => "usage",
        }
    }

    /// Exit codes keep what the verbs always returned (2 usage, 3 refused) and give ambiguity its
    /// own: a caller must be able to tell "pick one of these" from "there is nobody there".
    pub fn exit_code(self) -> i32 {
        match self {
            ErrorKind::Usage => 2,
            ErrorKind::AmbiguousTarget => AMBIGUOUS_EXIT_CODE,
            // The code a send that went stale after it was queued already ends with.
            ErrorKind::StaleTarget => 4,
            // A `--composer-only` line kept out of a dialog (sessionInputComposerOnlyExitCode).
            ErrorKind::DialogOpen => 6,
            _ => 3,
        }
    }
}

pub const AMBIGUOUS_EXIT_CODE: i32 = 8;

/// A send that was refused before anything was queued: what kind of refusal it is (the `--json`
/// `error.kind`), the exit code the command ends with (independent of the kind: the same kind ends
/// differently on different paths), and the sentence the caller prints.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
    pub kind: ErrorKind,
    pub exit_code: i32,
    pub message: String,
}

impl Refusal {
    pub fn new(kind: ErrorKind, exit_code: i32, message: impl Into<String>) -> Self {
        Refusal { kind, exit_code, message: message.into() }
    }
}

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CandidateInfo {
    pub address: Option<String>,
    pub provider: Option<String>,
    pub directory: Option<String>,
    pub state: Option<String>,
    pub supervisor_pid: Option<u32>,
}

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TargetInfo {
    pub scope: &'static str,
    pub address: Option<String>,
    pub provider: Option<String>,
    pub binding_id: Option<String>,
    /// The window as `tally session list --json` names it (`windows[].label`, `windows[].isSelf`): only
    /// an addressed dry run reports it, so a caller can confirm which window it is about to write to.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_self: Option<bool>,
}

impl TargetInfo {
    pub fn local(address: Option<String>, provider: Option<String>, binding_id: Option<String>) -> Self {
        TargetInfo { scope: "local", address, provider, binding_id, label: None, is_self: None }
    }

    pub fn listed(mut self, label: String, is_self: bool) -> Self {
        self.label = Some(label);
        self.is_self = Some(is_self);
        self
    }
}

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
pub struct Transport {
    pub kind: String,
    pub state: String,
    /// What the send left in the window: `nothing`, `partial`, `whole`, or `unknown` (no answer reached
    /// the caller, or the constructor was not told). Added to schema 1; readers that do not know it ignore it.
    pub written: &'static str,
}

/// What a send is known to have left, as the document reports it. `Unknown` is its own value, never a
/// missing one: a caller that heard nothing back must not read as one that wrote nothing.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Written {
    Known(WriteState),
    Unknown,
}

impl Written {
    pub fn as_str(self) -> &'static str {
        match self {
            Written::Known(WriteState::Nothing) => "nothing",
            Written::Known(WriteState::Partial) => "partial",
            Written::Known(WriteState::Whole) => "whole",
            Written::Unknown => "unknown",
        }
    }

    /// What a supervisor's answer says the line left. An explicit `written` wins (a word this build does
    /// not know is `Unknown`); an answer from before it is read fail-closed from `outcome`: only the
    /// outcomes decided before the first key count as `Nothing`, and one that also carries the legacy
    /// `writeMayHaveOccurred` flag is `Unknown`, never `Nothing`.
    pub fn from_supervisor(outcome: &str, written: Option<&str>, may_have_written: Option<bool>) -> Written {
        if let Some(w) = written {
            return match w {
                "nothing" => Written::Known(WriteState::Nothing),
                "partial" => Written::Known(WriteState::Partial),
                "whole" => Written::Known(WriteState::Whole),
                _ => Written::Unknown,
            };
        }
        match outcome {
            "submitted" | "first-sent" | "model-set" => Written::Known(WriteState::Whole),
            // The flag proves a byte went out, not how many.
            "failed-tty" if may_have_written == Some(true) => Written::Known(WriteState::Partial),
            // The menu was walked before these were answered, and a supervisor that predates `written` flagged none of it.
            "refused-unsafe-input" | "refused-too-long" | "refused-not-reporting" | "refused-expired" | "refused-dialog"
            | "moved-account" | "reopened-provider" | "refused-reopen-held" | "refused-model-no-tmux" | "stale-target"
                if may_have_written != Some(true) =>
            {
                Written::Known(WriteState::Nothing)
            }
            _ => Written::Unknown,
        }
    }
}

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
pub struct Receipt {
    pub state: &'static str,
    pub evidence: Option<&'static str>,
}

/// `received` only for Codex, and only when its own native prompt for this request was read back;
/// every other path (a Claude paste plus Return, a socket write, a native rc 0) is `unconfirmed`.
pub fn receipt(provider: &str, native_prompt_seen: bool) -> Receipt {
    if provider == "codex" && native_prompt_seen {
        Receipt { state: "received", evidence: Some("codex_native_prompt") }
    } else {
        Receipt { state: "unconfirmed", evidence: None }
    }
}

/// `not_requested` unless the send asked to wait (`--wait`, wait.rs). The fields after `cursor`
/// exist only on a waited send and are left out of the JSON otherwise, so a send that did not ask
/// serialises byte for byte as it did before. `phase` and `blocked_on` appear only on `timed_out`
/// (phase.rs).
#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Completion {
    pub state: &'static str,
    pub turn_id: Option<String>,
    pub cursor: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub evidence: Vec<TurnEvidence>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub elapsed_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocked_on: Option<&'static str>,
    /// Only on a `completed` wait that asked for it (`--result-text`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result_text: Option<claude_state::ResultText>,
}

impl Completion {
    pub fn not_requested() -> Self {
        Completion { state: "not_requested", turn_id: None, cursor: None, reason: None, evidence: vec![], elapsed_ms: None, phase: None, blocked_on: None, result_text: None }
    }

    /// What `--wait` exits with: 0 only for the turn that finished, 124 (as `timeout(1)`) when the
    /// deadline came first, 1 for every other ending.
    pub fn exit_code(&self) -> i32 {
        match self.state {
            "completed" => 0,
            "timed_out" => TIMED_OUT_EXIT_CODE,
            _ => 1,
        }
    }
}

pub const TIMED_OUT_EXIT_CODE: i32 = 124;

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
pub struct ErrorInfo {
    pub kind: &'static str,
    pub message: String,
    pub candidates: Vec<CandidateInfo>,
}

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Document {
    pub schema_version: u32,
    pub request_id: String,
    pub target: Option<TargetInfo>,
    pub transport: Transport,
    pub receipt: Receipt,
    pub completion: Completion,
    pub error: Option<ErrorInfo>,
}

fn base(target: Option<TargetInfo>, transport: Transport, receipt: Receipt, error: Option<ErrorInfo>) -> Document {
    Document {
        schema_version: SCHEMA_VERSION,
        request_id: new_uuid(),
        target,
        transport,
        receipt,
        completion: Completion::not_requested(),
        error,
    }
}

/// A send that never left: nothing was typed, queued or written.
pub fn refused(
    kind: ErrorKind,
    message: String,
    transport_kind: &str,
    candidates: Vec<CandidateInfo>,
    target: Option<TargetInfo>,
) -> Document {
    base(
        target,
        Transport { kind: transport_kind.into(), state: "not_sent".into(), written: "nothing" },
        Receipt { state: "none", evidence: None },
        Some(ErrorInfo { kind: kind.as_str(), message, candidates }),
    )
}

/// A send the transport took, for a caller that cannot say what it wrote: `written` is `unknown`. A caller
/// that can (or that heard nothing back) goes through `after_write`.
pub fn sent(target: Option<TargetInfo>, transport_kind: &str, transport_state: &str, receipt: Receipt) -> Document {
    base(target, Transport { kind: transport_kind.into(), state: transport_state.into(), written: "unknown" }, receipt, None)
}

/// A send that asked only to look (`--dry-run`): the state is the transport's own word, nothing was written, and
/// there is no receipt to have.
pub fn looked(target: Option<TargetInfo>, transport_kind: &str, transport_state: &str) -> Document {
    base(
        target,
        Transport { kind: transport_kind.into(), state: transport_state.into(), written: "nothing" },
        Receipt { state: "none", evidence: None },
        None,
    )
}

/// The document of a send that was attempted, built from what it is known to have written. Only
/// `Known(Nothing)` can come out as `not_sent` with receipt `none`; any other value keeps the caller's
/// transport state (`not_sent` and `unknown` both become `unconfirmed`) and a receipt of at most
/// `unconfirmed`, so a partly or wholly typed line is never reported as one that never left.
/// `error` may sit beside a non-`not_sent` transport: it says why the send stopped, `written` says what it left.
pub fn after_write(
    target: Option<TargetInfo>,
    transport_kind: &str,
    transport_state: &str,
    written: Written,
    receipt: Receipt,
    error: Option<ErrorInfo>,
) -> Document {
    let unconfirmed = Receipt { state: "unconfirmed", evidence: None };
    // A caller's `not_sent` (or empty) state cannot survive a write that left something.
    let kept = if transport_state.is_empty() || transport_state == "not_sent" { "unconfirmed" } else { transport_state };
    let (state, receipt) = match written {
        Written::Known(WriteState::Nothing) => ("not_sent", Receipt { state: "none", evidence: None }),
        Written::Known(WriteState::Whole) => (kept, if receipt.state == "none" { unconfirmed } else { receipt }),
        Written::Known(WriteState::Partial) => (kept, unconfirmed),
        Written::Unknown => ("unconfirmed", unconfirmed),
    };
    base(target, Transport { kind: transport_kind.into(), state: state.into(), written: written.as_str() }, receipt, error)
}

/// A send that asked to wait: what the transport did, how the wait ended, and what the send is known to
/// have left (`written`, never a constant). A state that says the line never left (`withdrawn`,
/// `not_sent`) survives only with `Nothing`: any other write turns it `unconfirmed`, and anything but a
/// whole write (or no write) leaves a receipt of at most `unconfirmed`.
pub fn waited(
    target: Option<TargetInfo>,
    transport_kind: &str,
    transport_state: &str,
    written: Written,
    receipt: Receipt,
    completion: Completion,
) -> Document {
    let never_left = matches!(transport_state, "withdrawn" | "not_sent");
    let unconfirmed = Receipt { state: "unconfirmed", evidence: None };
    let (state, receipt) = match written {
        Written::Known(WriteState::Nothing) if never_left => (transport_state, Receipt { state: "none", evidence: None }),
        Written::Known(WriteState::Nothing) => (transport_state, receipt),
        Written::Known(WriteState::Whole) if !never_left => (transport_state, receipt),
        Written::Known(WriteState::Whole) => ("unconfirmed", unconfirmed),
        _ => (if never_left { "unconfirmed" } else { transport_state }, unconfirmed),
    };
    let transport = Transport { kind: transport_kind.into(), state: state.into(), written: written.as_str() };
    Document { completion, ..base(target, transport, receipt, None) }
}

impl Document {
    /// The id the request was pinned under, so the document and the pin name one request; a send with
    /// no pin keeps the id the document made for itself.
    pub fn with_request_id(mut self, id: Option<String>) -> Self {
        if let Some(id) = id {
            self.request_id = id;
        }
        self
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "{}".into())
    }
}
