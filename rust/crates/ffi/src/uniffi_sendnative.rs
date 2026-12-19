//! UniFFI surface of `session-send::native`: the refusals of one native message. Swift reads the facts in
//! the order the command always did and prints what comes back; the sentence, `error.kind` and exit code
//! of every refusal are the Rust crate's.
use crate::uniffi_sendpreflight::FfiSendRefusal;
use crate::uniffi_sessionsend::FfiSendPin;
use crate::uniffi_slots::FfiWriteState;
use std::sync::Arc;
use tally_session_send::native as native_send;
use tally_session_send::permit::WriteState;

#[uniffi::export]
pub fn send_native_pin_stale(why: Option<String>) -> Option<FfiSendRefusal> {
    native_send::pin_stale(why.as_deref()).map(Into::into)
}

/// Which half of a Claude window's native address is missing.
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiNativeMissing {
    Socket,
    Conversation,
}

impl From<FfiNativeMissing> for native_send::NativeMissing {
    fn from(m: FfiNativeMissing) -> Self {
        match m {
            FfiNativeMissing::Socket => native_send::NativeMissing::Socket,
            FfiNativeMissing::Conversation => native_send::NativeMissing::Conversation,
        }
    }
}

impl From<native_send::NativeMissing> for FfiNativeMissing {
    fn from(m: native_send::NativeMissing) -> Self {
        match m {
            native_send::NativeMissing::Socket => FfiNativeMissing::Socket,
            native_send::NativeMissing::Conversation => FfiNativeMissing::Conversation,
        }
    }
}

/// What the inventory publishes for a window now: the socket and conversation UUID, or what is missing.
#[derive(uniffi::Enum)]
pub enum FfiNativeObserved {
    Address { socket: String, session: String },
    Missing { missing: FfiNativeMissing },
}

/// The socket to write to and the conversation the frame names, or the refusal that says there is none.
#[derive(uniffi::Enum)]
pub enum FfiNativeConversation {
    Named { socket: String, session: String },
    Refused { refusal: FfiSendRefusal },
}

#[uniffi::export]
pub fn send_native_conversation(
    session_key: String,
    pin: Option<FfiSendPin>,
    chosen: Option<String>,
    observed: FfiNativeObserved,
) -> FfiNativeConversation {
    let pin = pin.map(Into::into);
    let (socket, seen) = match &observed {
        FfiNativeObserved::Address { socket, session } => (socket.clone(), Ok(session.as_str())),
        FfiNativeObserved::Missing { missing } => (String::new(), Err((*missing).into())),
    };
    match native_send::conversation(&session_key, pin.as_ref(), chosen.as_deref(), seen) {
        Ok(session) => FfiNativeConversation::Named { socket, session },
        Err(r) => FfiNativeConversation::Refused { refusal: r.into() },
    }
}

#[derive(uniffi::Record, Clone, Copy)]
pub struct FfiProcessStamp {
    pub pid: u32,
    pub started_at: i64,
}

impl From<FfiProcessStamp> for native_send::Stamp {
    fn from(s: FfiProcessStamp) -> Self {
        native_send::Stamp { pid: s.pid, started_at: s.started_at }
    }
}

/// `<supervisor>.transcript`: the conversation the status line named and the Claude Code that drew it.
#[derive(uniffi::Record)]
pub struct FfiReportedConversation {
    pub id: String,
    pub claude_code: FfiProcessStamp,
}

impl FfiReportedConversation {
    fn view(&self) -> native_send::Reported<'_> {
        native_send::Reported { id: &self.id, claude_code: self.claude_code.into() }
    }
}

/// `<supervisor>.session`: the usage reading, which exists only after a billed turn.
#[derive(uniffi::Record)]
pub struct FfiUsageReading {
    pub account: String,
    pub conversation: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiRouteFacts {
    pub socket: bool,
    pub account: Option<String>,
    pub usage: Option<FfiUsageReading>,
    pub reported: Option<FfiReportedConversation>,
    pub child: Option<FfiProcessStamp>,
}

/// The conversation a Claude window can be reached in, or which half of its address is missing.
#[derive(uniffi::Enum)]
pub enum FfiNativeRoute {
    Ready { conversation: String },
    Missing { missing: FfiNativeMissing },
}

#[uniffi::export]
pub fn send_native_claude_route(facts: FfiRouteFacts) -> FfiNativeRoute {
    let route = native_send::RouteFacts {
        socket: facts.socket,
        account: facts.account.as_deref(),
        usage: facts.usage.as_ref().map(|u| native_send::UsageReading { account: &u.account, conversation: u.conversation.as_deref() }),
        reported: facts.reported.as_ref().map(FfiReportedConversation::view),
        child: facts.child.map(Into::into),
    };
    match native_send::claude_route(&route) {
        Ok(conversation) => FfiNativeRoute::Ready { conversation },
        Err(missing) => FfiNativeRoute::Missing { missing: missing.into() },
    }
}

/// The conversation a window's send address is bound to: the one being tailed, else the status line's report
/// for this child.
#[uniffi::export]
pub fn send_native_published_conversation(
    tailing: Option<String>,
    reported: Option<FfiReportedConversation>,
    child: Option<FfiProcessStamp>,
) -> Option<String> {
    native_send::published_conversation(tailing.as_deref(), reported.as_ref().map(FfiReportedConversation::view), child.map(Into::into))
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSocketEntry {
    Unreadable,
    Socket,
    Other,
}

#[uniffi::export]
pub fn send_native_socket_entry(entry: FfiSocketEntry) -> Option<FfiSendRefusal> {
    native_send::socket_entry(match entry {
        FfiSocketEntry::Unreadable => native_send::SocketEntry::Unreadable,
        FfiSocketEntry::Socket => native_send::SocketEntry::Socket,
        FfiSocketEntry::Other => native_send::SocketEntry::Other,
    })
    .map(Into::into)
}

#[uniffi::export]
pub fn send_native_argv_text(text: String) -> Option<FfiSendRefusal> {
    native_send::argv_text_problem(&text).map(Into::into)
}

#[uniffi::export]
pub fn send_native_file_length(length: Option<u64>) -> Option<FfiSendRefusal> {
    native_send::file_length_problem(length).map(Into::into)
}

#[uniffi::export]
pub fn send_native_file_text(text: Option<String>) -> Option<FfiSendRefusal> {
    native_send::file_text_problem(text.as_deref()).map(Into::into)
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiNativeFailure {
    FrameEncoding,
    MetadataEncoding,
    QueueStart,
}

#[uniffi::export]
pub fn send_native_failure(step: FfiNativeFailure) -> FfiSendRefusal {
    native_send::failure(match step {
        FfiNativeFailure::FrameEncoding => native_send::Failure::FrameEncoding,
        FfiNativeFailure::MetadataEncoding => native_send::Failure::MetadataEncoding,
        FfiNativeFailure::QueueStart => native_send::Failure::QueueStart,
    })
    .into()
}

/// What Swift reads about the listener at the far end of a connected socket, one fact per call.
#[uniffi::export(with_foreign)]
pub trait FfiPeerFacts: Send + Sync {
    fn start(&self, pid: u32) -> Option<String>;
    fn conversation(&self) -> Option<String>;
    fn stale(&self) -> Option<String>;
}

struct Facts(Arc<dyn FfiPeerFacts>);

impl native_send::PeerFacts for Facts {
    fn start(&self, pid: u32) -> Option<String> {
        self.0.start(pid)
    }
    fn conversation(&self) -> Option<String> {
        self.0.conversation()
    }
    fn stale(&self) -> Option<String> {
        self.0.stale()
    }
}

#[uniffi::export]
pub fn send_native_peer_accepts(pin: FfiSendPin, frame_session: String, peer_pid: u32, facts: Arc<dyn FfiPeerFacts>) -> bool {
    native_send::peer_accepts(&pin.into(), &frame_session, peer_pid, &Facts(facts))
}

#[uniffi::export]
pub fn send_native_write_refusal(state: FfiWriteState, peer_refused: bool) -> Option<FfiSendRefusal> {
    let state = match state {
        FfiWriteState::Nothing => WriteState::Nothing,
        FfiWriteState::Partial => WriteState::Partial,
        FfiWriteState::Whole => WriteState::Whole,
    };
    native_send::write_refusal(state, peer_refused).map(Into::into)
}

#[uniffi::export]
pub fn send_native_codex_queue_refused(status: i32) -> FfiSendRefusal {
    native_send::codex_queue_refused(status).into()
}

#[uniffi::export]
pub fn send_native_codex_home(is_directory: bool) -> Option<FfiSendRefusal> {
    native_send::codex_home_problem(is_directory).map(Into::into)
}

#[uniffi::export]
pub fn send_native_codex_text(text: String) -> Option<FfiSendRefusal> {
    native_send::codex_text_problem(&text).map(Into::into)
}

#[uniffi::export]
pub fn send_native_codex_executable(path: String) -> Option<FfiSendRefusal> {
    native_send::codex_executable_problem(&path).map(Into::into)
}

// ---- `codex_route`: whether a Codex window can be reached by `codex queue` ----

#[derive(uniffi::Record)]
pub struct FfiCodexRegistration {
    pub home: String,
    pub nonce: String,
    pub supervisor_current: bool,
    pub child: Option<FfiProcessStamp>,
    pub child_started_at_now: Option<i64>,
}

#[derive(uniffi::Record)]
pub struct FfiCodexBinding {
    pub nonce: String,
    pub session_id: String,
    pub transcript_path: String,
}

#[derive(uniffi::Record)]
pub struct FfiCodexRollout {
    pub under_home: bool,
    pub exists: bool,
    pub first_line: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiCodexFacts {
    pub registration: Option<FfiCodexRegistration>,
    pub binding: Option<FfiCodexBinding>,
    pub rollout: FfiCodexRollout,
    pub launch_args: Vec<String>,
    pub transitioning: bool,
}

/// The thread a Codex window can be messaged in, or the reason code and the note that says it truly.
#[derive(uniffi::Enum, Clone, PartialEq, Eq, Debug)]
pub enum FfiCodexRoute {
    Ready { home: String, thread: String },
    NotReady { code: String, note: String },
}

#[uniffi::export]
pub fn send_codex_route(facts: FfiCodexFacts) -> FfiCodexRoute {
    use tally_session_send::codex_route as c;
    let registration = facts.registration.as_ref().map(|r| c::Registration {
        home: &r.home,
        nonce: &r.nonce,
        supervisor_current: r.supervisor_current,
        child: r.child.map(Into::into),
        child_started_at_now: r.child_started_at_now,
    });
    let binding = facts.binding.as_ref().map(|b| c::Binding { nonce: &b.nonce, session_id: &b.session_id, transcript_path: &b.transcript_path });
    let rollout = c::Rollout { under_home: facts.rollout.under_home, exists: facts.rollout.exists, first_line: facts.rollout.first_line.as_deref() };
    match c::route(&c::Facts { registration, binding, rollout, launch_args: &facts.launch_args, transitioning: facts.transitioning }) {
        c::Route::Ready { home, thread } => FfiCodexRoute::Ready { home, thread },
        c::Route::NotReady(why) => FfiCodexRoute::NotReady { code: why.code().into(), note: why.note().into() },
    }
}

/// The one root rule: the hook that builds a Codex binding, the observer that follows it and the route agree.
#[uniffi::export]
pub fn send_codex_root_accepted(first_line: String, session_id: String, launch_args: Vec<String>) -> bool {
    tally_session_send::codex_route::root_accepted(&first_line, &session_id, &launch_args)
}

#[derive(uniffi::Enum, Clone, PartialEq, Eq, Debug)]
pub enum FfiCodexReceipt {
    Delivered { turn_id: String },
    Pending,
}

/// What a queued message came to, from what the target's rollout gained since it was queued.
#[uniffi::export]
pub fn send_codex_receipt(appended: String, expected: String) -> FfiCodexReceipt {
    match tally_session_send::codex_route::receipt(&appended, &expected) {
        tally_session_send::codex_route::Receipt::Delivered { turn_id } => FfiCodexReceipt::Delivered { turn_id },
        tally_session_send::codex_route::Receipt::Pending => FfiCodexReceipt::Pending,
    }
}
