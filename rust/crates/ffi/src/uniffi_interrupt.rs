//! UniFFI surface of `tally interrupt` (rust/crates/session-send/src/interrupt.rs). Swift carries the
//! request file, the supervisor's answer and the clock; what to stop, whether it stopped, and every
//! byte of the `--json` document and the exit code are decided in that crate.
use crate::uniffi_sendpreflight::FfiSendRefusal;
use crate::uniffi_sessionsend::{target, FfiSendError, FfiSendPin, FfiSendTarget};
use std::sync::{Arc, Mutex};
use tally_session_send::interrupt as ix;
use tally_session_send::interrupt_gate as gate;
use tally_session_send::result::Refusal;

#[derive(uniffi::Record, Clone)]
pub struct FfiInterruptLimits {
    pub default_timeout_secs: u32,
    pub max_timeout_secs: u32,
    pub dispatch_secs: u32,
    pub slot_max_age_ms: i64,
}

#[uniffi::export]
pub fn interrupt_limits() -> FfiInterruptLimits {
    FfiInterruptLimits {
        default_timeout_secs: ix::DEFAULT_TIMEOUT_SECS,
        max_timeout_secs: ix::MAX_TIMEOUT_SECS,
        dispatch_secs: ix::DISPATCH_SECS as u32,
        slot_max_age_ms: ix::SLOT_MAX_AGE_MS,
    }
}

#[derive(uniffi::Record, Clone)]
pub struct FfiInterruptArgs {
    /// nil when the command line is not valid; `message` says why.
    pub target: Option<String>,
    pub expect_turn: Option<String>,
    pub timeout_secs: u32,
    pub json: bool,
    pub message: String,
}

#[uniffi::export]
pub fn interrupt_parse_args(args: Vec<String>) -> FfiInterruptArgs {
    match ix::parse_args(&args) {
        Ok(a) => FfiInterruptArgs { target: Some(a.target), expect_turn: a.expect_turn, timeout_secs: a.timeout_secs, json: a.json, message: String::new() },
        Err(message) => FfiInterruptArgs { target: None, expect_turn: None, timeout_secs: 0, json: false, message },
    }
}

#[uniffi::export]
pub fn interrupt_result_name(request_id: String) -> String {
    ix::result_name(&request_id)
}

/// Why no interrupt request may be published for this window (`state`, `reason`), or nil when one may:
/// the provider is judged first, then whether its supervisor (this process, by start time) serves them.
#[uniffi::export]
pub fn interrupt_request_support(provider: String, state_dir: String, supervisor_pid: u32, supervisor_start: String) -> Option<FfiInterruptNotServed> {
    gate::request_support(&provider, state_dir.as_ref(), supervisor_pid, &supervisor_start)
        .map(|(state, reason)| FfiInterruptNotServed { state: state.into(), reason: reason.into() })
}

#[derive(uniffi::Record, Clone)]
pub struct FfiInterruptNotServed {
    pub state: String,
    pub reason: String,
}

#[uniffi::export]
pub fn interrupt_request_make(pin: FfiSendPin, expect_turn: Option<String>, timeout_secs: u32, now_ms: i64) -> Vec<u8> {
    ix::request_bytes(&pin.into(), expect_turn.as_deref(), timeout_secs, now_ms)
}

#[derive(uniffi::Record, Clone)]
pub struct FfiInterruptRequest {
    pub pin: FfiSendPin,
    pub expect_turn: Option<String>,
    pub timeout_secs: u32,
    /// Wall-clock ms after which the Esc may no longer be pressed for this request.
    pub deadline_ms: i64,
}

/// The request in a claimed file, or nil when it is not one this build understands.
#[uniffi::export]
pub fn interrupt_request_parse(bytes: Vec<u8>) -> Option<FfiInterruptRequest> {
    ix::parse_request(&bytes).map(|r| {
        let deadline_ms = ix::dispatch_deadline_ms(&r);
        FfiInterruptRequest { pin: r.pin.into(), expect_turn: r.expect_turn, timeout_secs: r.timeout_seconds, deadline_ms }
    })
}

#[derive(uniffi::Record, Clone)]
pub struct FfiInterruptPrepared {
    /// True: write the Esc, then answer with `interrupt_dispatch_sent(turn_id, cursor)`.
    pub go: bool,
    pub turn_id: Option<String>,
    pub cursor: u64,
    /// When not `go`: the report state and reason to answer with (`interrupt_dispatch_refused`).
    pub state: String,
    pub reason: String,
}

/// The supervisor's last look: read the window's transcript NOW and say which turn to stop. An
/// unreadable record is `unsupported_state`, never a guess.
#[uniffi::export]
pub fn interrupt_prepare(record_path: String, expect_turn: Option<String>) -> FfiInterruptPrepared {
    prepared(&record_path, |b| ix::prepare(b, expect_turn.as_deref()))
}

/// `interrupt_prepare` for a Codex window: `record_path` is its rollout, `thread` the conversation it is pinned to.
#[uniffi::export]
pub fn interrupt_prepare_codex(record_path: String, expect_turn: Option<String>, thread: String) -> FfiInterruptPrepared {
    prepared(&record_path, |b| ix::prepare_codex(b, expect_turn.as_deref(), &thread))
}

fn prepared(record_path: &str, judge: impl FnOnce(&[u8]) -> ix::Prepared) -> FfiInterruptPrepared {
    let refuse = |state: &str, reason: &str, turn_id: Option<String>| FfiInterruptPrepared {
        go: false,
        turn_id,
        cursor: 0,
        state: state.into(),
        reason: reason.into(),
    };
    let Ok(bytes) = std::fs::read(record_path) else { return refuse("unsupported_state", "record_unreadable", None) };
    match judge(&bytes) {
        ix::Prepared::Go { turn_id, cursor } => {
            FfiInterruptPrepared { go: true, turn_id: Some(turn_id), cursor, state: String::new(), reason: String::new() }
        }
        ix::Prepared::Refuse { state, reason, turn_id } => refuse(state, reason, turn_id),
    }
}

/// The answer of a Codex supervisor: as `interrupt_dispatch_sent`, naming the thread the rollout was proved to be.
#[uniffi::export]
pub fn interrupt_dispatch_sent_codex(request_id: String, turn_id: String, cursor: u64, thread: String) -> Vec<u8> {
    ix::Dispatch::sent(&request_id, &turn_id, cursor).with_thread(&thread).to_bytes()
}

#[uniffi::export]
pub fn interrupt_dispatch_sent(request_id: String, turn_id: String, cursor: u64) -> Vec<u8> {
    ix::Dispatch::sent(&request_id, &turn_id, cursor).to_bytes()
}

#[uniffi::export]
pub fn interrupt_dispatch_refused(request_id: String, state: String, reason: String, turn_id: Option<String>) -> Vec<u8> {
    ix::Dispatch::refused(&request_id, &state, &reason, turn_id.as_deref()).to_bytes()
}

/// The finished answer: a document and an exit code, opaque to Swift.
#[derive(uniffi::Object)]
pub struct FfiInterruptReport(ix::Report);

#[uniffi::export]
impl FfiInterruptReport {
    pub fn exit_code(&self) -> i32 {
        self.0.exit
    }

    pub fn json(&self) -> String {
        self.0.to_json()
    }

    /// The sentence a non-`--json` run prints.
    pub fn sentence(&self) -> String {
        self.0.sentence()
    }
}

fn report(r: ix::Report) -> Arc<FfiInterruptReport> {
    Arc::new(FfiInterruptReport(r))
}

/// A request that never reached a window (usage, no such address, ambiguity, a stale pin).
#[uniffi::export]
pub fn interrupt_error_report(kind: FfiSendError, message: String, target_row: Option<FfiSendTarget>) -> Arc<FfiInterruptReport> {
    report(ix::Report::error(kind.into(), message, target(target_row)))
}

/// The same, from a refusal Rust decided: its kind, sentence and exit code are reported as they are.
#[uniffi::export]
pub fn interrupt_refusal_report(refusal: FfiSendRefusal, target_row: Option<FfiSendTarget>) -> Arc<FfiInterruptReport> {
    report(ix::Report::refusal(Refusal::new(refusal.kind.into(), refusal.exit_code, refusal.message), target(target_row)))
}

/// Nothing was written, for a reason the CLI found itself (`provider_not_supported_yet`, `interrupt_busy`).
#[uniffi::export]
pub fn interrupt_refused_report(request_id: String, target_row: Option<FfiSendTarget>, state: String, reason: String) -> Arc<FfiInterruptReport> {
    report(ix::Report::refused(&request_id, target(target_row), ix::state_of(&state), &reason))
}

/// The supervisor never answered: the byte may or may not have been written.
#[uniffi::export]
pub fn interrupt_no_answer_report(request_id: String, target_row: Option<FfiSendTarget>) -> Arc<FfiInterruptReport> {
    report(ix::Report::no_answer(&request_id, target(target_row)))
}

enum Phase {
    Done(Arc<FfiInterruptReport>),
    Running(Box<ix::Run>),
}

/// What happens after the supervisor answered: a refusal that is already the final report, or a run
/// that follows the transcript until the interrupt shows up or the deadline passes.
#[derive(uniffi::Object)]
pub struct FfiInterruptRun(Mutex<Phase>);

/// Start from the supervisor's answer file. An answer this build cannot read is `no_answer`.
#[uniffi::export]
pub fn interrupt_begin(
    request_id: String,
    answer: Vec<u8>,
    target_row: Option<FfiSendTarget>,
    record_path: Option<String>,
    timeout_secs: u32,
) -> Arc<FfiInterruptRun> {
    let tgt = target(target_row);
    let phase = match ix::Dispatch::parse(&answer).filter(|d| d.request_id == request_id) {
        None => Phase::Done(report(ix::Report::no_answer(&request_id, tgt))),
        Some(d) => match ix::Run::begin(&d, tgt, record_path.as_deref().map(std::path::Path::new), timeout_secs) {
            ix::Begin::Done(r) => Phase::Done(report(*r)),
            ix::Begin::Running(run) => Phase::Running(run),
        },
    };
    Arc::new(FfiInterruptRun(Mutex::new(phase)))
}

#[uniffi::export]
impl FfiInterruptRun {
    /// nil while the answer is still open within the deadline. `alive`: the window's supervisor still runs.
    pub fn poll(&self, alive: bool) -> Option<Arc<FfiInterruptReport>> {
        let mut phase = self.0.lock().ok()?;
        match &mut *phase {
            Phase::Done(r) => Some(r.clone()),
            Phase::Running(run) => {
                let done = run.poll(alive)?;
                let r = report(done);
                *phase = Phase::Done(r.clone());
                Some(r)
            }
        }
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq)]
pub enum FfiGateProvider {
    Claude,
    Codex,
}

/// One thing only the supervisor can read (`interrupt_gate::Fact`).
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq)]
pub enum FfiGateFact {
    WindowMoved,
    Relaunch,
    Dialog,
    Draft,
    Typing,
    LastInput,
    Terminal,
    Prepared,
    Working,
    Version,
    Keymap,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiGateInput {
    /// Seconds since the epoch of the last keyboard reading; nil when there is none.
    pub at: Option<f64>,
    pub now: f64,
}

/// The facts the gates look at; nil is "not read yet" (`interrupt_gate::Facts`).
#[derive(uniffi::Record, Clone)]
pub struct FfiGateFacts {
    pub pin_supervisor: u32,
    pub supervisor_key: String,
    pub pin_provider: String,
    pub pin_conversation: Option<String>,
    pub record_path: Option<String>,
    pub record_id: Option<String>,
    pub window_moved: Option<bool>,
    pub relaunch: Option<bool>,
    pub dialog: Option<bool>,
    pub draft: Option<bool>,
    pub typing: Option<bool>,
    pub last_input: Option<FfiGateInput>,
    pub terminal_ready: Option<bool>,
    pub prepared: Option<FfiInterruptPrepared>,
    pub working: Option<bool>,
    pub version_ok: Option<bool>,
    pub keymap_custom: Option<bool>,
}

#[derive(uniffi::Enum, Clone)]
pub enum FfiGateStep {
    Need { fact: FfiGateFact },
    Refuse { state: String, reason: String, turn_id: Option<String> },
    Go { turn_id: String },
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq)]
pub enum FfiGatePressed {
    Done,
    Expired,
    Stale,
    Failed,
}

/// A refusal to answer with; `after_press` and `after_begin` return nil for "nothing to refuse".
#[derive(uniffi::Record, Clone)]
pub struct FfiGateRefusal {
    pub state: String,
    pub reason: String,
}

fn provider(p: FfiGateProvider) -> gate::Provider {
    match p {
        FfiGateProvider::Claude => gate::Provider::Claude,
        FfiGateProvider::Codex => gate::Provider::Codex,
    }
}

fn refusal(r: Option<(&str, &str)>) -> Option<FfiGateRefusal> {
    r.map(|(state, reason)| FfiGateRefusal { state: state.into(), reason: reason.into() })
}

/// Which gate answers next: a fact to read, the refusal to answer with, or go on to the write.
#[uniffi::export]
pub fn interrupt_gate_next(provider_of: FfiGateProvider, facts: FfiGateFacts) -> FfiGateStep {
    let f = gate::Facts {
        pin_supervisor: facts.pin_supervisor,
        supervisor_key: facts.supervisor_key,
        pin_provider: facts.pin_provider,
        pin_conversation: facts.pin_conversation,
        record_path: facts.record_path,
        record_id: facts.record_id,
        window_moved: facts.window_moved,
        relaunch: facts.relaunch,
        dialog: facts.dialog,
        draft: facts.draft,
        typing: facts.typing,
        last_input: facts.last_input.map(|i| gate::Input { at: i.at, now: i.now }),
        terminal_ready: facts.terminal_ready,
        prepared: facts.prepared.map(|p| gate::Look { go: p.go, turn_id: p.turn_id, state: p.state, reason: p.reason }),
        working: facts.working,
        version_ok: facts.version_ok,
        keymap_custom: facts.keymap_custom,
    };
    match gate::next(provider(provider_of), &f) {
        gate::Step::Need(n) => FfiGateStep::Need {
            fact: match n {
                gate::Fact::WindowMoved => FfiGateFact::WindowMoved,
                gate::Fact::Relaunch => FfiGateFact::Relaunch,
                gate::Fact::Dialog => FfiGateFact::Dialog,
                gate::Fact::Draft => FfiGateFact::Draft,
                gate::Fact::Typing => FfiGateFact::Typing,
                gate::Fact::LastInput => FfiGateFact::LastInput,
                gate::Fact::Terminal => FfiGateFact::Terminal,
                gate::Fact::Prepared => FfiGateFact::Prepared,
                gate::Fact::Working => FfiGateFact::Working,
                gate::Fact::Version => FfiGateFact::Version,
                gate::Fact::Keymap => FfiGateFact::Keymap,
            },
        },
        gate::Step::Refuse { state, reason, turn_id } => FfiGateStep::Refuse { state, reason, turn_id },
        gate::Step::Go { turn_id } => FfiGateStep::Go { turn_id },
    }
}

/// The refusal after a key press that did not send, or nil for a send.
#[uniffi::export]
pub fn interrupt_gate_after_press(provider_of: FfiGateProvider, pressed: FfiGatePressed, pin_refused: bool) -> Option<FfiGateRefusal> {
    let pressed = match pressed {
        FfiGatePressed::Done => gate::Pressed::Done,
        FfiGatePressed::Expired => gate::Pressed::Expired,
        FfiGatePressed::Stale => gate::Pressed::Stale,
        FfiGatePressed::Failed => gate::Pressed::Failed,
    };
    refusal(gate::after_press(provider(provider_of), pressed, pin_refused))
}

/// The refusal for a `beginWrite` that gave no permit; nil when the request was withdrawn (nobody is owed an answer).
#[uniffi::export]
pub fn interrupt_gate_after_begin(refusal_of: String) -> Option<FfiGateRefusal> {
    refusal(gate::after_begin_refusal(&refusal_of))
}
