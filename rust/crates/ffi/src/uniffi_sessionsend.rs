//! UniFFI surface of the send-address crate (rust/crates/session-send). Swift reads the roster and
//! the sidecar files, hands the rows over, and acts on the answer; every decision about which window
//! a selector names, and every byte of the `--json` result, is made in that crate.
use tally_session_send as ss;
use tally_session_send::request::{self, Pin, Stale};
use tally_session_send::resolve::{Candidate, Kind};
use tally_session_send::permit::WriteState;
use tally_session_send::result::{CandidateInfo, ErrorKind, TargetInfo, Written};

#[derive(uniffi::Record, Clone)]
pub struct FfiSendReading {
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub provider: String,
    pub checkout: Option<String>,
    pub phase: String,
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub conversation_id: Option<String>,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiSendAddress {
    pub address: String,
    pub binding_id: String,
}

impl From<ss::registry::Record> for FfiSendAddress {
    fn from(r: ss::registry::Record) -> Self {
        FfiSendAddress { address: r.address, binding_id: r.binding_id }
    }
}

/// Keep the window's sidecar in step with this tick's reading. Best-effort: nil means the address
/// could not be published (a damaged counter, a full disk), and the window simply has none yet.
#[uniffi::export]
pub fn send_address_publish(state_dir: String, counter_dir: String, reading: FfiSendReading) -> Option<FfiSendAddress> {
    let reading = ss::registry::Reading {
        supervisor_pid: reading.supervisor_pid,
        supervisor_start: reading.supervisor_start,
        provider: reading.provider,
        checkout: reading.checkout,
        phase: reading.phase,
        child_pid: reading.child_pid,
        child_start: reading.child_start,
        conversation_id: reading.conversation_id,
    };
    ss::registry::publish(state_dir.as_ref(), counter_dir.as_ref(), &reading).ok().map(Into::into)
}

/// The address a running supervisor published, or nil (none yet, unreadable, or left by a process
/// that has since been replaced).
#[uniffi::export]
pub fn send_address_read(state_dir: String, supervisor_pid: u32, supervisor_start: String) -> Option<FfiSendAddress> {
    ss::registry::read(state_dir.as_ref(), supervisor_pid, &supervisor_start).map(Into::into)
}

/// Whether `text` is exactly the form an address is written in.
#[uniffi::export]
pub fn send_address_valid(text: String) -> bool {
    ss::address::parse(&text).is_some()
}

#[derive(uniffi::Record, Clone)]
pub struct FfiSendCandidate {
    pub address: Option<String>,
    pub pid: Option<u32>,
    pub supervisor_pid: Option<u32>,
    pub directory: Option<String>,
    pub provider: Option<String>,
    pub state: Option<String>,
    /// The supervisor's kernel start time and the sidecar's binding id as read with the roster;
    /// `send_resolve_*` checks the window against them.
    pub supervisor_start: Option<String>,
    pub binding_id: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiMatchKind {
    One,
    NotFound,
    NoneOfProvider,
    Unaddressable,
    Ambiguous,
    Asleep,
    ProviderMismatch,
}

#[derive(uniffi::Record)]
pub struct FfiMatch {
    pub kind: FfiMatchKind,
    pub indices: Vec<u32>,
}

pub(crate) fn rows(candidates: Vec<FfiSendCandidate>) -> Vec<Candidate> {
    candidates
        .into_iter()
        .map(|c| Candidate {
            address: c.address,
            pid: c.pid,
            supervisor_pid: c.supervisor_pid,
            directory: c.directory,
            provider: c.provider,
            state: c.state,
            supervisor_start: c.supervisor_start,
            binding_id: c.binding_id,
        })
        .collect()
}

pub(crate) fn answer(o: ss::resolve::Outcome) -> FfiMatch {
    let kind = match o.kind {
        Kind::One => FfiMatchKind::One,
        Kind::NotFound => FfiMatchKind::NotFound,
        Kind::NoneOfProvider => FfiMatchKind::NoneOfProvider,
        Kind::Unaddressable => FfiMatchKind::Unaddressable,
        Kind::Ambiguous => FfiMatchKind::Ambiguous,
        Kind::Asleep => FfiMatchKind::Asleep,
        Kind::ProviderMismatch => FfiMatchKind::ProviderMismatch,
    };
    FfiMatch { kind, indices: o.indices.into_iter().map(|i| i as u32).collect() }
}

/// Which window(s) a checkout names. `indices` point into `candidates`.
#[uniffi::export]
pub fn send_match_directory(candidates: Vec<FfiSendCandidate>, directory: String, provider: Option<String>) -> FfiMatch {
    answer(ss::resolve::match_directory(&rows(candidates), &directory, provider.as_deref()))
}

/// Which window an address names.
#[uniffi::export]
pub fn send_match_target(candidates: Vec<FfiSendCandidate>, address: String, provider: Option<String>) -> FfiMatch {
    answer(ss::resolve::match_target(&rows(candidates), &address, provider.as_deref()))
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSendError {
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

impl From<FfiSendError> for ErrorKind {
    fn from(k: FfiSendError) -> Self {
        match k {
            FfiSendError::NotFound => ErrorKind::NotFound,
            FfiSendError::AmbiguousTarget => ErrorKind::AmbiguousTarget,
            FfiSendError::ProviderMismatch => ErrorKind::ProviderMismatch,
            FfiSendError::Asleep => ErrorKind::Asleep,
            FfiSendError::StaleTarget => ErrorKind::StaleTarget,
            FfiSendError::UnsupportedTransport => ErrorKind::UnsupportedTransport,
            FfiSendError::TargetUnavailable => ErrorKind::TargetUnavailable,
            FfiSendError::TargetBusy => ErrorKind::TargetBusy,
            FfiSendError::DialogOpen => ErrorKind::DialogOpen,
            FfiSendError::Usage => ErrorKind::Usage,
        }
    }
}

#[derive(uniffi::Record, Clone)]
pub struct FfiSendTarget {
    pub address: Option<String>,
    pub provider: Option<String>,
    pub binding_id: Option<String>,
    /// Set only by an addressed dry run (`FfiResolvedWindow::listed_target`).
    #[uniffi(default = None)]
    pub listed: Option<FfiListedWindow>,
}

/// How `tally session list --json` names the window a send resolved to.
#[derive(uniffi::Record, Clone)]
pub struct FfiListedWindow {
    pub label: String,
    pub is_self: bool,
}

pub(crate) fn target(t: Option<FfiSendTarget>) -> Option<TargetInfo> {
    t.map(|t| {
        let info = TargetInfo::local(t.address, t.provider, t.binding_id);
        match t.listed {
            Some(l) => info.listed(l.label, l.is_self),
            None => info,
        }
    })
}

/// The exit code a refusal of this kind ends the command with.
#[uniffi::export]
pub fn send_error_exit_code(kind: FfiSendError) -> i32 {
    ErrorKind::from(kind).exit_code()
}

/// What a send is known to have left, for the `--json` document. `Unknown` is for a caller that heard
/// nothing back; a permit never produces it (that is why `FfiWriteState` has no such case).
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiWritten {
    Nothing,
    Partial,
    Whole,
    Unknown,
}

impl From<FfiWritten> for Written {
    fn from(w: FfiWritten) -> Self {
        match w {
            FfiWritten::Nothing => Written::Known(WriteState::Nothing),
            FfiWritten::Partial => Written::Known(WriteState::Partial),
            FfiWritten::Whole => Written::Known(WriteState::Whole),
            FfiWritten::Unknown => Written::Unknown,
        }
    }
}

/// What a permit's write state is called in a `--json` document: the one place a state becomes a `written`,
/// so no Swift file needs its own conversion (and no suite has to compile one).
#[uniffi::export]
pub fn send_written_of_state(state: crate::uniffi_slots::FfiWriteState) -> FfiWritten {
    use crate::uniffi_slots::FfiWriteState as S;
    match state {
        S::Nothing => FfiWritten::Nothing,
        S::Partial => FfiWritten::Partial,
        S::Whole => FfiWritten::Whole,
    }
}

/// What a supervisor's answer says the line left (`Written::from_supervisor`): the one reading of an
/// answer that carries `written` and of one that predates it.
#[uniffi::export]
pub fn send_supervisor_written(outcome: String, written: Option<String>, may_have_written: Option<bool>) -> FfiWritten {
    Written::from_supervisor(&outcome, written.as_deref(), may_have_written).into()
}

impl From<Written> for FfiWritten {
    fn from(w: Written) -> Self {
        match w {
            Written::Known(WriteState::Nothing) => FfiWritten::Nothing,
            Written::Known(WriteState::Partial) => FfiWritten::Partial,
            Written::Known(WriteState::Whole) => FfiWritten::Whole,
            Written::Unknown => FfiWritten::Unknown,
        }
    }
}

fn candidate_infos(candidates: Vec<FfiSendCandidate>) -> Vec<CandidateInfo> {
    candidates
        .into_iter()
        .map(|c| CandidateInfo { address: c.address, provider: c.provider, directory: c.directory, state: c.state, supervisor_pid: c.supervisor_pid })
        .collect()
}

/// The `--json` document of a send that never left.
#[uniffi::export]
pub fn send_refused_json(
    kind: FfiSendError,
    message: String,
    transport_kind: String,
    candidates: Vec<FfiSendCandidate>,
    target_row: Option<FfiSendTarget>,
    request_id: Option<String>,
) -> String {
    ss::result::refused(kind.into(), message, &transport_kind, candidate_infos(candidates), target(target_row)).with_request_id(request_id).to_json()
}

/// The binding a send is pinned to (rust/crates/session-send/src/request.rs), as the request file
/// carries it. Built only by `send_pin_make`; Swift never fills one in by hand.
#[derive(uniffi::Record, Clone, PartialEq, Eq, Debug)]
pub struct FfiSendPin {
    pub request_id: String,
    pub address: String,
    pub provider: String,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub conversation_id: Option<String>,
    pub binding_id: String,
    pub deadline_ms: i64,
}

impl From<Pin> for FfiSendPin {
    fn from(p: Pin) -> Self {
        FfiSendPin {
            request_id: p.request_id,
            address: p.address,
            provider: p.provider,
            supervisor_pid: p.supervisor_pid,
            supervisor_start: p.supervisor_start,
            child_pid: p.child_pid,
            child_start: p.child_start,
            conversation_id: p.conversation_id,
            binding_id: p.binding_id,
            deadline_ms: p.deadline_ms,
        }
    }
}

impl From<FfiSendPin> for Pin {
    fn from(p: FfiSendPin) -> Self {
        Pin {
            request_id: p.request_id,
            address: p.address,
            provider: p.provider,
            supervisor_pid: p.supervisor_pid,
            supervisor_start: p.supervisor_start,
            child_pid: p.child_pid,
            child_start: p.child_start,
            conversation_id: p.conversation_id,
            binding_id: p.binding_id,
            deadline_ms: p.deadline_ms,
        }
    }
}

/// nil while the pin still names the window, otherwise the sentence for why it no longer does.
/// `live_supervisor_start` and `live_child_start` are the kernel start times of the pinned pids as read just now.
#[uniffi::export]
pub fn send_pin_stale(
    state_dir: String,
    pin: FfiSendPin,
    now_ms: i64,
    live_supervisor_start: Option<String>,
    live_child_start: Option<String>,
) -> Option<String> {
    let stale: Option<Stale> = request::verify(
        state_dir.as_ref(),
        &pin.into(),
        now_ms,
        live_supervisor_start.as_deref(),
        live_child_start.as_deref(),
    )
    .err();
    stale.map(|s| s.message())
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSlotResult {
    Written,
    /// A live request already holds the slot; nothing of this one was written.
    Busy,
    Failed,
}

/// How one `--wait` ended, opaque to Swift: it only reads the exit code and a one-line sentence, and
/// hands the whole back to `send_line_end_waited_json`.
#[derive(uniffi::Object)]
pub struct FfiSendCompletion(pub(crate) ss::result::Completion);

#[uniffi::export]
impl FfiSendCompletion {
    pub fn exit_code(&self) -> i32 {
        self.0.exit_code()
    }

    /// `completed`, `timed_out`, ...: the document's `completion.state`.
    pub fn state(&self) -> String {
        self.0.state.to_string()
    }

    /// This wait handed its turn to the caller: records it in the window's look-at ledger when the
    /// state counts (`seen::mark_consumed`; only `completed` does). False: nothing was written.
    pub fn mark_consumed(&self, state_dir: String, supervisor_pid: u32, supervisor_start: String, conversation_id: Option<String>) -> bool {
        let (Some(conversation), Some(turn)) = (conversation_id, self.0.turn_id.as_deref()) else { return false };
        ss::seen::mark_consumed(std::path::Path::new(&state_dir), supervisor_pid, &supervisor_start, &conversation, turn, self.0.state).unwrap_or(false)
    }

    /// The sentence a non-`--json` wait prints.
    pub fn sentence(&self) -> String {
        let c = &self.0;
        let turn = c.turn_id.as_deref().map(|t| format!(" (turn {t})")).unwrap_or_default();
        let why = c.reason.map(|r| format!(": {r}")).unwrap_or_default();
        format!("{}{turn}{why}", c.state)
    }
}
