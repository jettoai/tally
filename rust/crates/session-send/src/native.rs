//! The refusals of one native message (`tally message`), decided once for both providers. Swift reads
//! each fact in the order the command always read it (a socket's attributes, the body, the peer's pid)
//! and hands it here; what comes back is the whole refusal (sentence, `error.kind`, exit code) and
//! Swift prints it. Nothing here touches a socket, a file or a process.
//!
//! The exit code is the refusal's own and is NOT the kind's default: a native `target_unavailable` ends 1
//! (the transport failed) where an unresolved window ends 3.

use crate::permit::WriteState;
use crate::preflight::foundation_blank;
pub use crate::refusal::NativeMissing;
use crate::refusal::native_address_missing;
use crate::request::{self, Pin};
use crate::result::{ErrorKind, Refusal};

/// The largest body a message carries, in bytes of UTF-8.
pub const MAX_BODY_BYTES: u64 = 65_536;

fn blank(text: &str) -> bool {
    text.trim_matches(foundation_blank).is_empty()
}

fn nothing_sent(kind: ErrorKind, exit_code: i32, what: &str) -> Refusal {
    Refusal::new(kind, exit_code, format!("{what} Nothing was sent."))
}

/// The pin no longer names the window (`why` is the pin's own sentence), so nothing was written anywhere.
pub fn pin_stale(why: Option<&str>) -> Option<Refusal> {
    why.map(|why| {
        Refusal::new(
            ErrorKind::StaleTarget,
            4,
            format!("stale: {why}, so nothing was sent and it was not sent anywhere else"),
        )
    })
}

/// The conversation a frame names, or why there is none. `chosen` is what the pinned window held when it
/// was chosen, `observed` what the inventory says now (`Err`: it publishes no verified socket and UUID pair,
/// and which half is missing).
/// A pin vouches only for the conversation it recorded, and that must still be the one on the socket. The
/// frame names the chosen conversation, never a newer one; without a pin there is only the observed one.
pub fn conversation(
    session_key: &str,
    pin: Option<&Pin>,
    chosen: Option<&str>,
    observed: Result<&str, NativeMissing>,
) -> Result<String, Refusal> {
    let observed = observed
        .map_err(|missing| Refusal::new(ErrorKind::TargetUnavailable, 3, native_address_missing(session_key, missing)))?;
    if let Some(pin) = pin {
        if chosen != Some(observed) || !request::conversation_is_pinned(pin, observed) {
            return Err(Refusal::new(
                ErrorKind::StaleTarget,
                4,
                "stale: the window's conversation changed since the address was resolved, so nothing was sent and it \
                 was not sent anywhere else",
            ));
        }
    }
    Ok(chosen.unwrap_or(observed).to_string())
}

/// A process by pid and kernel start time (microseconds): a reused pid has another start.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Stamp {
    pub pid: u32,
    pub started_at: i64,
}

/// What the status line reported (`<supervisor>.transcript`): the conversation, and the Claude Code that drew it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Reported<'a> {
    pub id: &'a str,
    pub claude_code: Stamp,
}

/// The supervisor's usage reading (`<supervisor>.session`), which only exists once a turn has been billed.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct UsageReading<'a> {
    pub account: &'a str,
    pub conversation: Option<&'a str>,
}

/// What the inventory read about one Claude window, to decide whether it can be reached natively.
#[derive(Clone, Copy, Debug)]
pub struct RouteFacts<'a> {
    /// A socket is really at the child's path.
    pub socket: bool,
    /// The account the supervisor published for the window (`<supervisor>.account`).
    pub account: Option<&'a str>,
    pub usage: Option<UsageReading<'a>>,
    pub reported: Option<Reported<'a>>,
    /// The running child, as the process table says now.
    pub child: Option<Stamp>,
}

/// The conversation the status line named, when it was drawn by this very child.
fn reported_by(reported: Option<Reported<'_>>, child: Option<Stamp>) -> Option<&str> {
    reported.filter(|r| Some(r.claude_code) == child && crate::machine::uuid_shape(r.id)).map(|r| r.id)
}

/// THE CONVERSATION A WINDOW CAN BE REACHED IN, or which half is missing. The socket and the status line's
/// report (stamped with the child that drew it) are enough, and they exist before the first turn; the usage
/// reading is only a cross-check when there is one: another account, or another conversation than the
/// report names, is a handoff or a `/clear` in flight and refuses.
pub fn claude_route(facts: &RouteFacts) -> Result<String, NativeMissing> {
    if !facts.socket {
        return Err(NativeMissing::Socket);
    }
    let (Some(account), Some(id)) = (facts.account, reported_by(facts.reported, facts.child)) else {
        return Err(NativeMissing::Conversation);
    };
    if facts.usage.is_some_and(|u| u.account != account || u.conversation.is_some_and(|c| c != id)) {
        return Err(NativeMissing::Conversation);
    }
    Ok(id.to_string())
}

/// The conversation the window's send address is bound to: the one the supervisor is tailing, else the one
/// the status line reported for this child (a window nobody has typed in has no transcript file yet).
pub fn published_conversation(tailing: Option<&str>, reported: Option<Reported<'_>>, child: Option<Stamp>) -> Option<String> {
    tailing.or_else(|| reported_by(reported, child)).map(str::to_string)
}

/// What the file system says a socket path is.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SocketEntry {
    Unreadable,
    Socket,
    Other,
}

pub fn socket_entry(entry: SocketEntry) -> Option<Refusal> {
    match entry {
        SocketEntry::Socket => None,
        SocketEntry::Unreadable => Some(nothing_sent(ErrorKind::TargetUnavailable, 1, "Native socket is unavailable.")),
        SocketEntry::Other => Some(nothing_sent(ErrorKind::Usage, 2, "Message target path is not a socket.")),
    }
}

const ARGV_BODY: &str = "Message must be nonempty and at most 65536 bytes of UTF-8.";
const FILE_BODY: &str = "Message must be a nonempty UTF-8 file of at most 65536 bytes.";

/// A body given as an argument.
pub fn argv_text_problem(text: &str) -> Option<Refusal> {
    (text.len() as u64 > MAX_BODY_BYTES || blank(text)).then(|| nothing_sent(ErrorKind::Usage, 2, ARGV_BODY))
}

/// A body given as a file, first by what was read (`None`: unreadable) before it is decoded.
pub fn file_length_problem(length: Option<u64>) -> Option<Refusal> {
    length
        .is_none_or(|n| n > MAX_BODY_BYTES)
        .then(|| nothing_sent(ErrorKind::Usage, 2, FILE_BODY))
}

/// …then by its text (`None`: not UTF-8).
pub fn file_text_problem(text: Option<&str>) -> Option<Refusal> {
    text.is_none_or(blank).then(|| nothing_sent(ErrorKind::Usage, 2, FILE_BODY))
}

/// The steps that only ever end one way.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Failure {
    FrameEncoding,
    MetadataEncoding,
    QueueStart,
}

pub fn failure(step: Failure) -> Refusal {
    let what = match step {
        Failure::FrameEncoding => "Native message encoding failed.",
        Failure::MetadataEncoding => "Native message metadata encoding failed.",
        Failure::QueueStart => "Native queue could not start.",
    };
    nothing_sent(ErrorKind::TargetUnavailable, 1, what)
}

/// What Swift reads about the process at the far end of a connected socket, one fact per call and only
/// when the facts before it did not already refuse.
pub trait PeerFacts {
    /// The kernel start of the listener.
    fn start(&self, pid: u32) -> Option<String>;
    /// The conversation the inventory names for the window now.
    fn conversation(&self) -> Option<String>;
    /// Why the pin is stale, read now.
    fn stale(&self) -> Option<String>;
}

/// Whether the listener at the far end is still the window the frame was addressed to: the pinned child
/// (pid and start), the conversation the frame names, and a pin that is still current, asked in that order.
pub fn peer_accepts(pin: &Pin, frame_session: &str, peer_pid: u32, facts: &dyn PeerFacts) -> bool {
    let Some(start) = facts.start(peer_pid) else { return false };
    request::peer_is_pinned_child(pin, peer_pid, &start)
        && facts.conversation().as_deref() == Some(frame_session)
        && request::conversation_is_pinned(pin, frame_session)
        && facts.stale().is_none()
}

/// How the write ended. `peer_refused` is that the listener was read and was not the window; a listener
/// that could not be read is a failed write, not a refusal.
pub fn write_refusal(state: WriteState, peer_refused: bool) -> Option<Refusal> {
    if state == WriteState::Whole {
        return None;
    }
    Some(if peer_refused {
        let tail = if state == WriteState::Nothing {
            "Nothing was sent, and it was not sent anywhere else."
        } else {
            "Part of the frame may have been written before that, and no more of it was sent."
        };
        Refusal::new(
            ErrorKind::StaleTarget,
            4,
            format!("stale: the process now listening on that socket is not the window this message was addressed to. {tail}"),
        )
    } else {
        Refusal::new(ErrorKind::TargetUnavailable, 1, "Native socket write failed. Delivery is unknown; no retry was made.")
    })
}

/// `codex queue` ran and exited `status` (not 0): the queue may or may not have taken the message.
pub fn codex_queue_refused(status: i32) -> Refusal {
    Refusal::new(
        ErrorKind::TargetUnavailable,
        1,
        format!("Codex refused the queued message (exit {status}). Delivery is unknown; no retry was made."),
    )
}

pub fn codex_home_problem(is_directory: bool) -> Option<Refusal> {
    (!is_directory).then(|| nothing_sent(ErrorKind::Usage, 2, "Message target home does not exist."))
}

pub fn codex_text_problem(text: &str) -> Option<Refusal> {
    text.contains('\0').then(|| nothing_sent(ErrorKind::Usage, 2, "Codex messages cannot contain NUL bytes."))
}

pub fn codex_executable_problem(path: &str) -> Option<Refusal> {
    (!path.starts_with('/')).then(|| nothing_sent(ErrorKind::Usage, 2, "Could not resolve a native Codex executable."))
}
