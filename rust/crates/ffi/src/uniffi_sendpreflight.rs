//! UniFFI surface of `session-send::monitoring` and `preflight`: what a supervisor can be sent, why
//! not, and what a line must satisfy before it is queued. Swift hands over the supervisor pid and state
//! dir; the real process probe (one kernel read per pid, never the process table) is supplied here.
use crate::uniffi_sessionsend::FfiSendError;
use std::path::Path;
use std::sync::Arc;
use tally_agent_census::proc::{Probe, SysProbe};
use tally_session_send as ss;
use tally_session_send::result::{ErrorKind, Refusal};

/// A refusal before anything was queued: the `--json` kind, the exit code and the sentence.
#[derive(uniffi::Record)]
pub struct FfiSendRefusal {
    pub kind: FfiSendError,
    pub exit_code: i32,
    pub message: String,
}

impl From<ErrorKind> for FfiSendError {
    fn from(k: ErrorKind) -> Self {
        match k {
            ErrorKind::NotFound => FfiSendError::NotFound,
            ErrorKind::AmbiguousTarget => FfiSendError::AmbiguousTarget,
            ErrorKind::ProviderMismatch => FfiSendError::ProviderMismatch,
            ErrorKind::Asleep => FfiSendError::Asleep,
            ErrorKind::StaleTarget => FfiSendError::StaleTarget,
            ErrorKind::UnsupportedTransport => FfiSendError::UnsupportedTransport,
            ErrorKind::TargetUnavailable => FfiSendError::TargetUnavailable,
            ErrorKind::TargetBusy => FfiSendError::TargetBusy,
            ErrorKind::DialogOpen => FfiSendError::DialogOpen,
            ErrorKind::Usage => FfiSendError::Usage,
        }
    }
}

impl From<Refusal> for FfiSendRefusal {
    fn from(r: Refusal) -> Self {
        FfiSendRefusal { kind: r.kind.into(), exit_code: r.exit_code, message: r.message }
    }
}

/// The kernel start time of one process in microseconds, the generation a registration was written against.
pub(crate) fn process_start(pid: i32) -> Option<i64> {
    u32::try_from(pid).ok().and_then(|p| SysProbe.process(p)).map(|row| row.start_us)
}

fn with_monitor<T>(dir: &str, f: impl FnOnce(&ss::monitoring::Monitor) -> T) -> T {
    f(&ss::monitoring::Monitor::new(Path::new(dir), &process_start))
}

/// Whether anything marks this supervisor as a monitored (Codex) registration, damaged or not.
#[uniffi::export]
pub fn send_monitoring_is_marked(pid: String, dir: String) -> bool {
    with_monitor(&dir, |m| m.is_marked(&pid))
}

#[uniffi::export]
pub fn send_monitoring_presence_is_live(pid: String, dir: String) -> bool {
    with_monitor(&dir, |m| m.presence_is_live(&pid))
}

#[uniffi::export]
pub fn send_monitoring_supports_direct_send(pid: String, dir: String) -> bool {
    with_monitor(&dir, |m| m.supports_direct_send(&pid))
}

/// Why a line cannot be typed into this session, or nil when it can.
#[uniffi::export]
pub fn send_monitoring_send_refusal(pid: String, dir: String) -> Option<FfiSendRefusal> {
    with_monitor(&dir, |m| m.send_refusal(&pid)).map(Into::into)
}

/// Why this session's account, model or reload cannot be changed, or nil for an unmarked one.
#[uniffi::export]
pub fn send_monitoring_control_refusal(pid: String, dir: String) -> Option<FfiSendRefusal> {
    with_monitor(&dir, |m| m.control_refusal(&pid)).map(Into::into)
}

/// Asked only for a session that can take a direct line: whether a clear would reopen it (reading the
/// project default is not free).
#[uniffi::export(with_foreign)]
pub trait FfiCodexClears: Send + Sync {
    fn codex_clears(&self) -> bool;
}

#[uniffi::export]
pub fn send_monitoring_supported_actions(pid: String, dir: String, clears: Arc<dyn FfiCodexClears>) -> Vec<String> {
    with_monitor(&dir, |m| m.supported_actions(&pid, &|| clears.codex_clears()))
        .into_iter()
        .map(str::to_string)
        .collect()
}

/// A line longer than `max_bytes` of UTF-8.
#[uniffi::export]
pub fn send_line_length_problem(text: String, max_bytes: u32) -> Option<String> {
    ss::preflight::length_problem(&text, max_bytes as usize)
}

/// What a Codex composer cannot be given, or nil.
#[uniffi::export]
pub fn send_codex_prompt_problem(text: String) -> Option<String> {
    ss::preflight::codex_prompt_problem(&text).map(str::to_string)
}

/// What the chosen session itself can take: direct input at all, then (Codex) the prompt rules, or for a
/// clear whether the window can reopen (`clears`, asked only for a Codex clear).
#[uniffi::export]
pub fn send_line_admission(pid: String, dir: String, text: String, is_clear: bool, clears: Arc<dyn FfiCodexClears>) -> Option<FfiSendRefusal> {
    with_monitor(&dir, |m| ss::preflight::line_admission(m, &pid, &text, is_clear, &|| clears.codex_clears())).err().map(Into::into)
}

/// The provider a `tally session clear` reopens a `current` window as, or nil to clear the way that
/// provider always has (`reopen::clear_reopen_target`). `declared` is the project's default provider.
#[uniffi::export]
pub fn send_clear_reopen_target(current: String, declared: Option<String>) -> Option<String> {
    ss::reopen::clear_reopen_target(&current, declared.as_deref())
}

/// What a line sent to an explicitly named window is, when that window has no conversation yet.
#[derive(uniffi::Enum)]
pub enum FfiFirstPrompt {
    /// The ordinary admission (`send_line_admission`) answers.
    NotFirst,
    Admit,
    Refused { refusal: FfiSendRefusal },
}

#[uniffi::export]
pub fn send_first_prompt_admission(pid: String, dir: String, text: String, explicit_target: bool) -> FfiFirstPrompt {
    match with_monitor(&dir, |m| ss::preflight::first_prompt_admission(m, &pid, &text, explicit_target)) {
        ss::preflight::FirstPrompt::Not => FfiFirstPrompt::NotFirst,
        ss::preflight::FirstPrompt::Admit => FfiFirstPrompt::Admit,
        ss::preflight::FirstPrompt::Refused(r) => FfiFirstPrompt::Refused { refusal: r.into() },
    }
}

/// Whether a launch opens a new, empty conversation (`preflight::first_prompt_launch`).
#[uniffi::export]
pub fn send_first_prompt_launch(args: Vec<String>) -> bool {
    ss::preflight::first_prompt_launch(&args)
}

/// What the supervisor read off one window at one instant (`preflight::FirstPromptFacts`).
#[derive(uniffi::Record)]
pub struct FfiFirstPromptFacts {
    pub launch_fresh: bool,
    pub idle_ready: bool,
    pub fresh_idle: bool,
    pub osc_at_boundary: bool,
    pub composer_drawn: bool,
    pub human_input_seen: bool,
    pub input_pending: bool,
    pub outer_input_waiting: bool,
    pub can_send: bool,
    pub terminal_owned: bool,
    pub unbound: bool,
    pub relaunch_planned: bool,
    pub spent: bool,
    pub picker_up: bool,
}

/// Whether the composer is open to one first prompt; `returning` is the look just before the Return.
#[uniffi::export]
pub fn send_first_prompt_open(facts: FfiFirstPromptFacts, returning: bool) -> bool {
    ss::preflight::first_prompt_open(
        &ss::preflight::FirstPromptFacts {
            launch_fresh: facts.launch_fresh,
            idle_ready: facts.idle_ready,
            fresh_idle: facts.fresh_idle,
            osc_at_boundary: facts.osc_at_boundary,
            composer_drawn: facts.composer_drawn,
            human_input_seen: facts.human_input_seen,
            input_pending: facts.input_pending,
            outer_input_waiting: facts.outer_input_waiting,
            can_send: facts.can_send,
            terminal_owned: facts.terminal_owned,
            unbound: facts.unbound,
            relaunch_planned: facts.relaunch_planned,
            spent: facts.spent,
            picker_up: facts.picker_up,
        },
        returning,
    )
}

/// Whether a request stamped `epoch_ms` is past `ttl` seconds at `now`.
#[uniffi::export]
pub fn send_input_expired(epoch_ms: i64, now: f64, ttl: f64) -> bool {
    ss::preflight::expired(epoch_ms, now, ttl)
}

#[uniffi::export]
pub fn send_input_answer_life(wait_seconds: Option<i64>, default_wait: f64) -> f64 {
    ss::preflight::answer_life(wait_seconds, default_wait)
}

/// What a `--wait` send has when it starts (the intent and the environment, read by Swift).
#[derive(uniffi::Record)]
pub struct FfiWaitFacts {
    pub has_seconds: bool,
    pub has_pin: bool,
    pub has_window: bool,
    pub text: String,
    pub max_bytes: u32,
    pub inside_waited_window: bool,
    pub address: String,
}

/// The refusals a `--wait` send meets before it takes the wait slot, in the order they are asked.
#[uniffi::export]
pub fn send_wait_preflight(facts: FfiWaitFacts) -> Option<FfiSendRefusal> {
    ss::preflight::wait_preflight(&ss::preflight::WaitFacts {
        has_seconds: facts.has_seconds,
        has_pin: facts.has_pin,
        has_window: facts.has_window,
        text: &facts.text,
        max_bytes: facts.max_bytes as usize,
        inside_waited_window: facts.inside_waited_window,
        address: &facts.address,
    })
    .err()
    .map(Into::into)
}

#[uniffi::export]
pub fn send_wait_slot_refusal(busy: bool, address: String) -> FfiSendRefusal {
    ss::preflight::wait_slot_refusal(busy, &address).into()
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiVersionGate {
    ComposerOnly,
    ModelPick,
    ClearReopen,
}

/// Why a line cannot be queued for a supervisor of this build, or nil. The caller compares the versions
/// (`at_least`); the verdict and the sentence are Rust's.
#[uniffi::export]
pub fn send_version_refusal(
    gate: FfiVersionGate,
    since: String,
    version: Option<String>,
    at_least: bool,
    reopen_target: Option<String>,
) -> Option<String> {
    let gate = match gate {
        FfiVersionGate::ComposerOnly => ss::preflight::Gate::ComposerOnly,
        FfiVersionGate::ModelPick => ss::preflight::Gate::ModelPick,
        FfiVersionGate::ClearReopen => ss::preflight::Gate::ClearReopen,
    };
    ss::preflight::version_refusal(gate, &since, version.as_deref(), at_least, reopen_target.as_deref())
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiHonourability {
    Honoured,
    AfterSelfUpdate,
    TooOld,
}

impl From<FfiHonourability> for ss::preflight::Honourability {
    fn from(h: FfiHonourability) -> Self {
        match h {
            FfiHonourability::Honoured => ss::preflight::Honourability::Honoured,
            FfiHonourability::AfterSelfUpdate => ss::preflight::Honourability::AfterSelfUpdate,
            FfiHonourability::TooOld => ss::preflight::Honourability::TooOld,
        }
    }
}

/// A supervisor too old to read a request at all is refused before anything is queued.
#[uniffi::export]
pub fn send_honourability_refusal(honourability: FfiHonourability) -> Option<FfiSendRefusal> {
    ss::preflight::honourability_refusal(honourability.into()).map(Into::into)
}

/// What a line queued for a supervisor from another build is told once it was queued.
#[uniffi::export]
pub fn send_skew_note(honourability: FfiHonourability, queued_life: u32) -> Option<String> {
    ss::preflight::skew_note(honourability.into(), queued_life)
}

#[uniffi::export]
pub fn send_model_queue_refusal(provider: String, session_key: String, since: String, version: Option<String>, at_least: bool) -> Option<String> {
    ss::preflight::model_queue_refusal(&provider, &session_key, &since, version.as_deref(), at_least)
}

/// `tmux_known` is false when the launch record cannot say whether the window runs in tmux.
#[uniffi::export]
pub fn send_model_no_tmux_refusal(session_key: String, provider: String, tmux_known: bool, in_tmux: bool, herdr_terminal: String) -> Option<String> {
    ss::preflight::model_no_tmux_refusal(&session_key, &provider, tmux_known.then_some(in_tmux), &herdr_terminal)
}
